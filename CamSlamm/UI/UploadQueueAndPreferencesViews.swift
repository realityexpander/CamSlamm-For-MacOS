import AppKit
import AVFoundation
import ImageIO
import StoreKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 6. Upload Queue Window

public struct UploadQueueWindowView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var selectedItemID: UUID?
    @State private var hasUnsavedInspectorEdits: Bool = false
    @State private var pendingSelectionID: UUID?
    @State private var showDiscardEditsAlert: Bool = false
    @State private var actionError: String?
    @State private var sidebarWidth: CGFloat = 300
    @State private var itemPendingRemoveOnly: UploadQueueItem?
    @State private var itemPendingRemoveAndDelete: UploadQueueItem?

    private static let minSidebarWidth: CGFloat = 250
    private static let maxSidebarWidth: CGFloat = 460

    public init(appState: AppState) {
        self.appState = appState
    }

    private var selectedItem: UploadQueueItem? {
        if let id = selectedItemID,
           let match = appState.uploadQueueManager.items.first(where: { $0.id == id }) {
            return match
        }
        return appState.uploadQueueManager.items.first
    }

    private var activeItemID: UUID? {
        selectedItem?.id
    }

    private var listSelectionBinding: Binding<UUID?> {
        Binding(
            get: { activeItemID },
            set: { newID in
                guard newID != activeItemID else { return }
                if hasUnsavedInspectorEdits {
                    pendingSelectionID = newID
                    showDiscardEditsAlert = true
                } else {
                    selectedItemID = newID
                }
            }
        )
    }

    public var body: some View {
        HStack(spacing: 0) {
            // Left: Recordings Queue List + "+" Add Video footer
            VStack(spacing: 0) {
                List(selection: listSelectionBinding) {
                    ForEach(appState.uploadQueueManager.items) { item in
                        let hasCustomTitle = !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let isCurrentlyEditing = (item.id == activeItemID)
                        let videoPath = UploadQueueManager.resolvedVideoPath(for: item)
                            ?? item.sourceFilename
                            ?? item.sidebarDisplayTitle
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.sidebarDisplayTitle)
                                    .font(.headline)
                                    .foregroundStyle(hasCustomTitle ? .primary : .secondary)
                                    .lineLimit(1)
                                    .help(videoPath)
                                Spacer()
                                statusBadge(for: item.status)
                            }

                            RecordedAgoCaptionView(
                                fileSizeBytes: item.fileSizeBytes,
                                createdAt: item.createdAt
                            )

                            if item.status == .uploading {
                                let progress = appState.uploadQueueManager.progressByItemID[item.id] ?? 0
                                HStack(spacing: 6) {
                                    ProgressView(value: progress)
                                        .progressViewStyle(.linear)
                                    Text("\(Int((progress * 100).rounded()))%")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 32, alignment: .trailing)
                                    Button {
                                        appState.uploadQueueManager.cancelUpload(id: item.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Cancel Upload")
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                        .listRowBackground(
                            isCurrentlyEditing
                                ? RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.accentColor.opacity(0.16))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color.accentColor.opacity(0.32), lineWidth: 1)
                                    )
                                    .padding(.horizontal, 2)
                                : nil
                        )
                        .tag(item.id)
                        .contextMenu {
                            Button("Reveal Recording in Finder...") {
                                revealVideoInFinder(item)
                            }
                            Divider()
                            Button("Remove from Queue...") {
                                itemPendingRemoveOnly = item
                            }
                            Button("Remove from Queue and Delete Video File...", role: .destructive) {
                                itemPendingRemoveAndDelete = item
                            }
                        }
                    }
                }

                Divider()

                HStack {
                    Button {
                        addVideoFilesToQueue()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.callout.weight(.semibold))
                            Text("Add Video File to Queue...")
                                .font(.caption.weight(.medium))
                        }
                    }
                    .buttonStyle(.borderless)
                    .help("Add Video File to Queue...")

                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .windowBackgroundColor))
            }
            .frame(width: sidebarWidth)

            // Steady 4 pt left-right resize divider
            QueueSplitDividerView(
                sidebarWidth: $sidebarWidth,
                minWidth: Self.minSidebarWidth,
                maxWidth: Self.maxSidebarWidth
            )
            .frame(width: QueueSplitDividerView.dividerWidth)

            // Right: Metadata, Transcription, AI Thumbnail & Upload Actions
            if let item = selectedItem {
                UploadQueueItemInspector(
                    appState: appState,
                    item: item,
                    actionError: $actionError,
                    hasUnsavedEdits: $hasUnsavedInspectorEdits
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No Recordings in Queue",
                    systemImage: "tray",
                    description: Text("Stop a recording or click \"+\" below the queue to add a video file for YouTube upload.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 780, minHeight: 540)
        .onAppear {
            DispatchQueue.main.async {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
            if selectedItemID == nil {
                selectedItemID = appState.uploadQueueManager.items.first?.id
            }
            appState.refreshConfiguredAIProviders()
            Task {
                await appState.loadThumbnailPresets()
            }
            appState.openWindowHandler = { [openWindow] windowID in
                openWindow(id: windowID)
            }
        }
        .onChange(of: appState.uploadQueueManager.items.map(\.id)) { _, ids in
            if let current = selectedItemID, !ids.contains(current) {
                selectedItemID = ids.first
                hasUnsavedInspectorEdits = false
            } else if selectedItemID == nil {
                selectedItemID = ids.first
            }
        }
        .onChange(of: appState.pendingOpenPreferencesRequest) { _, _ in
            openWindow(id: CamSlammWindowID.preferences)
        }
        .alert("Discard Edits?", isPresented: $showDiscardEditsAlert) {
            Button("Discard Edits", role: .destructive) {
                hasUnsavedInspectorEdits = false
                selectedItemID = pendingSelectionID
                pendingSelectionID = nil
            }
            Button("Cancel", role: .cancel) {
                pendingSelectionID = nil
            }
        } message: {
            Text("You have unsaved draft edits for this video. Discard your unsaved edits and switch to the selected video? Transcriptions, generated thumbnails, and saved presets will be retained.")
        }
        .alert(
            "Remove from Queue?",
            isPresented: Binding(
                get: { itemPendingRemoveOnly != nil },
                set: { if !$0 { itemPendingRemoveOnly = nil } }
            ),
            presenting: itemPendingRemoveOnly
        ) { target in
            Button("Remove", role: .destructive) {
                let targetID = target.id
                itemPendingRemoveOnly = nil
                Task {
                    do {
                        try await appState.uploadQueueManager.removeItem(id: targetID)
                        if selectedItemID == targetID {
                            hasUnsavedInspectorEdits = false
                            selectedItemID = appState.uploadQueueManager.items.first?.id
                        }
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                itemPendingRemoveOnly = nil
            }
        } message: { target in
            Text("Remove \"\(target.sidebarDisplayTitle)\" from the Upload Queue? The video file on disk will not be deleted.")
        }
        .alert(
            "Remove from Queue and Delete Video File?",
            isPresented: Binding(
                get: { itemPendingRemoveAndDelete != nil },
                set: { if !$0 { itemPendingRemoveAndDelete = nil } }
            ),
            presenting: itemPendingRemoveAndDelete
        ) { target in
            Button("Delete Video File", role: .destructive) {
                let targetID = target.id
                let folderBookmark = appState.profiles.first(where: { $0.id == target.profileID })?.outputFolderBookmark
                    ?? appState.activeProfile.outputFolderBookmark
                itemPendingRemoveAndDelete = nil
                Task {
                    do {
                        try await appState.uploadQueueManager.removeItemAndDeleteVideoFile(
                            id: targetID,
                            outputFolderBookmark: folderBookmark
                        )
                        if selectedItemID == targetID {
                            hasUnsavedInspectorEdits = false
                            selectedItemID = appState.uploadQueueManager.items.first?.id
                        }
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                itemPendingRemoveAndDelete = nil
            }
        } message: { target in
            Text("Remove \"\(target.sidebarDisplayTitle)\" from the Upload Queue and move its video file on disk to the Trash?")
        }
    }

    private func addVideoFilesToQueue() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Video to Queue"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        let urls = panel.urls
        let profile = appState.activeProfile
        Task {
            var lastAddedID: UUID?
            for url in urls {
                do {
                    let imported = try await appState.uploadQueueManager.importVideoFile(
                        url: url,
                        profile: profile
                    )
                    lastAddedID = imported.id
                } catch {
                    actionError = error.localizedDescription
                }
            }
            if let lastAddedID, !hasUnsavedInspectorEdits || selectedItemID == nil {
                selectedItemID = lastAddedID
            }
        }
    }

    private func revealVideoInFinder(_ item: UploadQueueItem) {
        var isStale = false
        if let url = try? URL(
            resolvingBookmarkData: item.videoFileBookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if let str = String(data: item.videoFileBookmark, encoding: .utf8),
                  let url = URL(string: str) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func statusBadge(for status: UploadItemStatus) -> some View {
        let (label, color): (String, Color) = switch status {
        case .draft: ("Draft", .secondary)
        case .transcribing: ("Transcribing", .blue)
        case .generatingThumbnail: ("Thumbnail", .purple)
        case .queued: ("Queued", .teal)
        case .uploading: ("Uploading", .orange)
        case .waitingForQuota: ("Quota Wait", .yellow)
        case .uploaded: ("Uploaded", .green)
        case .failed: ("Failed", .red)
        }
        return Text(label)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.2), in: Capsule())
            .foregroundStyle(color)
    }
}

/// Leaf view that isolates the 1-second timer tick so parent split views and cursor tracking areas are never invalidated.
private struct RecordedAgoCaptionView: View {
    let fileSizeBytes: Int64
    let createdAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            Text(
                UploadQueueManager.recordedAgoDescription(
                    fileSizeBytes: fileSizeBytes,
                    createdAt: createdAt,
                    now: timeline.date
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}

/// AppKit-backed vertical split divider that maintains a steady `NSCursor.resizeLeftRight` cursor while hovering and dragging.
private struct QueueSplitDividerView: NSViewRepresentable {
    static let dividerWidth: CGFloat = 4

    @Binding var sidebarWidth: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat

    func makeNSView(context: Context) -> SteadyResizeDividerNSView {
        let view = SteadyResizeDividerNSView()
        configureCallbacks(for: view)
        return view
    }

    func updateNSView(_ nsView: SteadyResizeDividerNSView, context: Context) {
        configureCallbacks(for: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SteadyResizeDividerNSView, context: Context) -> CGSize? {
        CGSize(width: Self.dividerWidth, height: proposal.height ?? NSView.noIntrinsicMetric)
    }

    private func configureCallbacks(for view: SteadyResizeDividerNSView) {
        view.currentWidthProvider = { sidebarWidth }
        view.onWidthUpdated = { proposed in
            let clamped = min(max(proposed, minWidth), maxWidth)
            if abs(sidebarWidth - clamped) > 0.25 {
                sidebarWidth = clamped
            }
        }
    }
}

@MainActor
private final class SteadyResizeDividerNSView: NSView {
    var currentWidthProvider: (() -> CGFloat)?
    var onWidthUpdated: ((CGFloat) -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private var isPointerInside: Bool = false
    private var isDraggingDivider: Bool = false
    private var dragStartScreenX: CGFloat = 0
    private var dragStartWidth: CGFloat = 300

    override var intrinsicContentSize: NSSize {
        NSSize(width: QueueSplitDividerView.dividerWidth, height: NSView.noIntrinsicMetric)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.separatorColor.setFill()
        let lineX = (bounds.width - 1.0) * 0.5
        NSRect(x: lineX, y: 0, width: 1.0, height: bounds.height).fill()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        NSCursor.resizeLeftRight.set()
    }

    override func mouseMoved(with event: NSEvent) {
        if isPointerInside || isDraggingDivider {
            NSCursor.resizeLeftRight.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        if !isDraggingDivider {
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        isDraggingDivider = true
        dragStartScreenX = NSEvent.mouseLocation.x
        dragStartWidth = currentWidthProvider?() ?? 300
        NSCursor.resizeLeftRight.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingDivider else { return }
        NSCursor.resizeLeftRight.set()
        let deltaX = NSEvent.mouseLocation.x - dragStartScreenX
        onWidthUpdated?(dragStartWidth + deltaX)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingDivider else { return }
        isDraggingDivider = false
        NSCursor.pop()
        if isPointerInside {
            NSCursor.resizeLeftRight.set()
        }
    }
}


private struct MovieFramePickerTarget: Identifiable {
    let id = UUID()
    let url: URL
    let didStartSecurityScope: Bool
}

private enum PromptImageImportCandidate {
    case valid(ThumbnailPromptImageRef)
    case oversized(url: URL, bookmark: Data?, width: Int, height: Int)
}

private struct PendingOversizedPromptImport: Identifiable {
    let id = UUID()
    let candidates: [PromptImageImportCandidate]
    let oversizedFilenames: [String]
    let ignoredOverflowCount: Int
    let relinkIndex: Int?
}

private struct PendingThumbnailImageImport: Identifiable {
    let id = UUID()
    let url: URL
    let bookmark: Data?
    let rawData: Data
    let width: Int
    let height: Int
}

private struct PendingDeleteGeneratedThumbnail: Identifiable {
    var id: String { filename }
    let filename: String
    let filePath: String
}

private struct UploadQueueItemInspector: View {
    @Bindable var appState: AppState
    let item: UploadQueueItem
    @Binding var actionError: String?
    @Binding var hasUnsavedEdits: Bool
    @Environment(\.openWindow) private var openWindow

    @State private var title: String = ""
    @State private var descriptionText: String = ""
    @State private var tagsText: String = ""
    @State private var privacyStatus: YouTubePrivacyStatus = .private
    @State private var scheduledPublishAt: Date = Date().addingTimeInterval(3600)
    @State private var releaseDays: Int = 0
    @State private var releaseHours: Int = 1
    @State private var releaseMinutes: Int = 0
    @State private var showAIMetadataDraftSheet: Bool = false
    @State private var showAutoThumbnailPromptSheet: Bool = false
    @State private var categoryID: String = "22"
    @State private var thumbnailPromptDescription: String = ""
    @State private var promptImages: [ThumbnailPromptImageRef] = []
    @State private var selectedPresetID: UUID?
    @State private var hoveredPromptImageID: UUID?
    @State private var promptImagesRevision: Int = 0
    @State private var thumbnailNSImage: NSImage?
    @State private var resolvedThumbnailPath: String?
    @State private var isHoveringMainThumbnail: Bool = false
    @State private var thumbnailVariationCount: Int = 1
    @State private var generatedVariationImages: [(filename: String, filePath: String, image: NSImage)] = []
    @State private var hoveredGeneratedVariationFilename: String?
    @State private var pendingDeleteGeneratedVariation: PendingDeleteGeneratedThumbnail?
    @State private var thumbnailSavedBanner: String?
    @State private var isSyncingFields: Bool = false
    @State private var moviePickerTarget: MovieFramePickerTarget?

    @State private var pendingAspectRatioThumbnail: PendingThumbnailImageImport?
    @State private var pendingOversizedThumbnail: PendingThumbnailImageImport?

    @State private var pendingOversizedImport: PendingOversizedPromptImport?
    @State private var isReducingPromptImages: Bool = false
    @State private var reductionCompletedCount: Int = 0
    @State private var reductionTotalCount: Int = 0
    @State private var reductionCurrentFilename: String = ""
    @State private var reductionTask: Task<Void, Never>?
    @State private var tenImageLimitWarningMessage: String?

    private enum QueuePresetRenameTarget: Identifiable {
        case videoTitle(UUID)
        case thumbnailPrompt(UUID)
        case tags(UUID)
        case videoDescription(UUID)

        var id: String {
            switch self {
            case .videoTitle(let id): return "title-\(id.uuidString)"
            case .thumbnailPrompt(let id): return "thumb-\(id.uuidString)"
            case .tags(let id): return "tags-\(id.uuidString)"
            case .videoDescription(let id): return "desc-\(id.uuidString)"
            }
        }

        var sectionTitle: String {
            switch self {
            case .videoTitle: return "Video Title"
            case .thumbnailPrompt: return "AI Thumbnail Prompt"
            case .tags: return "Tags"
            case .videoDescription: return "Video Content Description"
            }
        }
    }

    @State private var selectedTitlePresetID: UUID?
    @State private var showSaveTitlePresetSheet: Bool = false
    @State private var newTitlePresetName: String = ""
    @State private var saveTitlePresetError: String?
    @State private var showDeleteTitlePresetSheet: Bool = false
    @State private var titlePresetIDToDelete: UUID?

    @State private var showSavePresetSheet: Bool = false
    @State private var newPresetName: String = ""
    @State private var savePresetError: String?
    @State private var showDeletePresetSheet: Bool = false
    @State private var presetIDToDelete: UUID?

    @State private var selectedDescriptionPresetID: UUID?
    @State private var showSaveDescriptionPresetSheet: Bool = false
    @State private var newDescriptionPresetName: String = ""
    @State private var saveDescriptionPresetError: String?
    @State private var showDeleteDescriptionPresetSheet: Bool = false
    @State private var descriptionPresetIDToDelete: UUID?

    @State private var selectedTagsPresetID: UUID?
    @State private var showSaveTagsPresetSheet: Bool = false
    @State private var newTagsPresetName: String = ""
    @State private var saveTagsPresetError: String?
    @State private var showDeleteTagsPresetSheet: Bool = false
    @State private var tagsPresetIDToDelete: UUID?

    @State private var renamePresetTarget: QueuePresetRenameTarget?
    @State private var renamePresetName: String = ""
    @State private var renamePresetError: String?

    private var itemProfile: Profile {
        appState.profiles.first(where: { $0.id == item.profileID }) ?? appState.activeProfile
    }

    private var activeTitlePresetName: String? {
        guard let id = selectedTitlePresetID else { return nil }
        return itemProfile.videoTitlePresets.first(where: { $0.id == id })?.name
    }

    private var activePresetName: String? {
        guard let id = selectedPresetID else { return nil }
        return itemProfile.thumbnailPromptPresets.first(where: { $0.id == id })?.name
    }

    private var activeDescriptionPresetName: String? {
        guard let id = selectedDescriptionPresetID else { return nil }
        return itemProfile.videoDescriptionPresets.first(where: { $0.id == id })?.name
    }

    private var activeTagsPresetName: String? {
        guard let id = selectedTagsPresetID else { return nil }
        return itemProfile.videoTagsPresets.first(where: { $0.id == id })?.name
    }

    private var thumbnailHoverPath: String {
        if let explicit = item.localThumbnailFilePath, !explicit.isEmpty {
            return explicit
        }
        if let resolved = resolvedThumbnailPath, !resolved.isEmpty {
            return resolved
        }
        return item.localThumbnailFilename ?? ""
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                aiProviderBanner

                if let err = actionError ?? item.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }

                // Thumbnail Preview + AI Actions
                HStack(alignment: .top, spacing: 14) {
                    VStack(spacing: 6) {
                        Group {
                            if let nsImage = thumbnailNSImage {
                                Image(nsImage: nsImage)
                                    .resizable()
                                    .aspectRatio(16 / 9, contentMode: .fill)
                                    .help(thumbnailHoverPath)
                                    .contextMenu {
                                        Button("Reveal in Finder...") {
                                            revealMainThumbnailInFinder()
                                        }
                                        Divider()
                                        Button("Remove Image", role: .destructive) {
                                            removeMainThumbnail()
                                        }
                                    }
                            } else {
                                ZStack {
                                    Color.secondary.opacity(0.14)
                                    Button("Set Thumbnail Image...") {
                                        chooseThumbnailFile()
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                        .frame(width: 224, height: 126)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                        )
                        .onHover { hovering in
                            isHoveringMainThumbnail = hovering
                        }

                        if thumbnailNSImage != nil {
                            Button("Set Thumbnail Image...") {
                                chooseThumbnailFile()
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            aiProgressStatusIcon(
                                isWorking: item.status == .transcribing,
                                isCompleted: !(item.transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                            )

                            Button {
                                runTranscribeAndDraft()
                            } label: {
                                HStack(spacing: 6) {
                                    Text("Transcribe & Draft Metadata")
                                    Text("⌘⇧T")
                                        .font(.caption.weight(.semibold))
                                        .opacity(0.75)
                                }
                            }
                            .keyboardShortcut("t", modifiers: [.shift, .command])
                            .disabled(item.status == .transcribing || item.status == .uploading)

                            Button {
                                showAIMetadataDraftSheet = true
                            } label: {
                                Image(systemName: "gearshape")
                                    .symbolRenderingMode(.monochrome)
                                    .font(.body)
                            }
                            .buttonStyle(.borderless)
                            .help("View & edit AI-generated Title, Description, Synopsis & Transcript")

                            Toggle("Auto-generate upon end of recording", isOn: Binding(
                                get: { itemProfile.autoTranscribeAfterRecording },
                                set: { enabled in
                                    var updated = itemProfile
                                    updated.autoTranscribeAfterRecording = enabled
                                    appState.updateProfile(updated)
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .font(.callout)
                        }

                        HStack(spacing: 8) {
                            aiProgressStatusIcon(
                                isWorking: item.status == .generatingThumbnail,
                                isCompleted: !(item.generatedThumbnailFilenames?.isEmpty ?? true)
                            )

                            Button {
                                runAutoGenerateThumbnail()
                            } label: {
                                HStack(spacing: 6) {
                                    Text("Auto-Generate AI Thumbnail")
                                    Text("⌘⌥G")
                                        .font(.caption.weight(.semibold))
                                        .opacity(0.75)
                                }
                            }
                            .keyboardShortcut("g", modifiers: [.command, .option])
                            .disabled(item.status == .generatingThumbnail || item.status == .uploading)

                            Button {
                                showAutoThumbnailPromptSheet = true
                            } label: {
                                Image(systemName: "gearshape")
                                    .symbolRenderingMode(.monochrome)
                                    .font(.body)
                            }
                            .buttonStyle(.borderless)
                            .help("Edit Auto-Generate AI Thumbnail prompt script")

                            Toggle("Auto-generate thumbnail after transcription", isOn: Binding(
                                get: { itemProfile.autoGenerateThumbnailAfterTranscription },
                                set: { enabled in
                                    var updated = itemProfile
                                    updated.autoGenerateThumbnailAfterTranscription = enabled
                                    appState.updateProfile(updated)
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .font(.callout)
                        }

                        HStack(spacing: 12) {
                            Button("Reveal Recording in Finder") {
                                revealInFinder()
                            }

                            if let videoID = item.uploadedVideoID,
                               let studioURL = URL(string: "https://studio.youtube.com/video/\(videoID)/edit") {
                                Link("Open in YouTube Studio", destination: studioURL)
                            }
                        }
                    }
                }

                // Bottom caption for Top Thumbnail section: shows full file path on hover, otherwise default hint
                if isHoveringMainThumbnail && thumbnailNSImage != nil && !thumbnailHoverPath.isEmpty {
                    Text(thumbnailHoverPath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                } else {
                    Text("Hover over thumbnail to view its file path, right click to remove it.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                }

                Divider()

                // Video Title section (YouTube 100-char limit; empty falls back to filename slug on upload)
                videoTitleSection

                // Section 7: AI Thumbnail Prompt (Thumbnail Description, 1..10 Prompt Images, Presets, Variations & Generate button)
                aiThumbnailPromptSection

                // Section 8: After AI Thumbnail Generation section — Privacy + Default (left) & Category popup + Default (right)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        HStack(spacing: 12) {
                            Picker("Privacy", selection: $privacyStatus) {
                                Text("Private").tag(YouTubePrivacyStatus.private)
                                Text("Unlisted").tag(YouTubePrivacyStatus.unlisted)
                                Text("Public").tag(YouTubePrivacyStatus.public)
                                Text("Release at Future Date").tag(YouTubePrivacyStatus.scheduled)
                            }
                            .frame(maxWidth: 230)

                            Toggle("Default", isOn: Binding(
                                get: { itemProfile.defaultPrivacyStatus == privacyStatus },
                                set: { isDefault in
                                    if isDefault {
                                        appState.setDefaultPrivacyStatus(privacyStatus, forProfileID: itemProfile.id)
                                    } else if itemProfile.defaultPrivacyStatus == privacyStatus {
                                        appState.setDefaultPrivacyStatus(nil, forProfileID: itemProfile.id)
                                    }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .help("Automatically use this privacy setting for future recordings")
                        }

                        Spacer(minLength: 24)

                        HStack(spacing: 12) {
                            Picker("Category", selection: $categoryID) {
                                ForEach(YouTubeVideoCategory.options(includingCustomID: categoryID)) { cat in
                                    Text(cat.name).tag(cat.id)
                                }
                            }
                            .frame(maxWidth: 245)

                            Toggle("Default", isOn: Binding(
                                get: { itemProfile.defaultCategoryID == categoryID },
                                set: { isDefault in
                                    if isDefault {
                                        appState.setDefaultCategoryID(categoryID, forProfileID: itemProfile.id)
                                    } else if itemProfile.defaultCategoryID == categoryID {
                                        appState.setDefaultCategoryID(nil, forProfileID: itemProfile.id)
                                    }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .help("Automatically set this category for the next video recorded")
                        }
                    }

                    if privacyStatus == .scheduled {
                        scheduledReleaseDateSection
                    }
                }

                // Tags section with per-Profile Presets & Default checkbox
                tagsSection

                // Video Content Description section with live YouTube illegal-text highlighting & per-Profile Presets
                videoContentDescriptionSection

                HStack(spacing: 10) {
                    Button {
                        saveEdits()
                    } label: {
                        HStack(spacing: 6) {
                            Text("Save Draft")
                            Text("⌘⌥S")
                                .font(.caption.weight(.semibold))
                                .opacity(0.75)
                        }
                    }
                    .keyboardShortcut("s", modifiers: [.command, .option])

                    Button("Revert Changes") {
                        revertEdits()
                    }
                    .disabled(!hasUnsavedEdits)
                    .help("Discard unsaved draft edits (keeps transcripts, generated thumbnails, and presets)")

                    Spacer()

                    if item.status == .uploading {
                        Button(role: .destructive) {
                            appState.uploadQueueManager.cancelUpload(id: item.id)
                        } label: {
                            Label("Cancel Upload", systemImage: "xmark.circle")
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(role: .destructive) {
                        Task { try? await appState.uploadQueueManager.removeItem(id: item.id) }
                    } label: {
                        Text("Remove from Queue")
                    }

                    Button {
                        triggerUpload()
                    } label: {
                        HStack(spacing: 6) {
                            Label(
                                item.status == .uploaded ? "Uploaded" : "Upload to YouTube",
                                systemImage: "arrow.up.circle.fill"
                            )
                            if item.status != .uploaded {
                                Text("⌘⏎")
                                    .font(.caption.weight(.semibold))
                                    .opacity(0.85)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(item.status == .uploading || item.status == .uploaded)
                }
            }
            .padding(16)
        }
        .onAppear {
            appState.refreshConfiguredAIProviders()
            syncFieldsFromItem()
        }
        .onChange(of: item.id) { _, _ in syncFieldsFromItem() }
        .onChange(of: title) { _, newValue in
            let clamped = YouTubeTitleValidator.clamp(newValue)
            if clamped != newValue {
                title = clamped
            }
        }
        .onChange(of: currentDraftSnapshot) { _, newSnapshot in
            guard !isSyncingFields else { return }
            hasUnsavedEdits = (newSnapshot != item.draftSnapshot)
        }
        .onChange(of: item.draftSnapshot) { _, newPersisted in
            hasUnsavedEdits = (currentDraftSnapshot != newPersisted)
        }
        .onChange(of: item.localThumbnailFilename) { _, _ in loadThumbnailPreview() }
        .onChange(of: item.generatedThumbnailFilenames) { _, _ in loadGeneratedVariationPreviews() }
        .sheet(item: $moviePickerTarget) { target in
            MovieThumbnailFramePickerSheet(
                movieURL: target.url,
                didStartSecurityScope: target.didStartSecurityScope,
                onPickImageData: { rawData in
                    Task {
                        do {
                            _ = try await appState.uploadQueueManager.setThumbnailImageData(
                                rawData,
                                sourceFilePath: target.url.path,
                                forItemID: item.id
                            )
                            loadThumbnailPreview()
                            actionError = nil
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                }
            )
        }
        .sheet(isPresented: $showSaveTitlePresetSheet) {
            SaveVideoTitlePresetSheet(
                presetName: $newTitlePresetName,
                errorMessage: $saveTitlePresetError,
                profileName: itemProfile.name,
                onSave: {
                    do {
                        let created = try appState.saveVideoTitlePreset(
                            name: newTitlePresetName,
                            titleText: title,
                            forProfileID: itemProfile.id
                        )
                        selectedTitlePresetID = created.id
                        showSaveTitlePresetSheet = false
                    } catch {
                        saveTitlePresetError = error.localizedDescription
                    }
                }
            )
        }
        .sheet(isPresented: $showDeleteTitlePresetSheet) {
            DeleteVideoTitlePresetSheet(
                presets: itemProfile.videoTitlePresets,
                selectedID: $titlePresetIDToDelete,
                onDelete: { id in
                    appState.deleteVideoTitlePreset(id: id, forProfileID: itemProfile.id)
                    if selectedTitlePresetID == id {
                        selectedTitlePresetID = nil
                    }
                    showDeleteTitlePresetSheet = false
                }
            )
        }
        .sheet(isPresented: $showSavePresetSheet) {
            SaveThumbnailPresetSheet(
                presetName: $newPresetName,
                errorMessage: $savePresetError,
                imageCount: promptImages.count,
                onSave: {
                    do {
                        let created = try appState.saveThumbnailPreset(
                            name: newPresetName,
                            promptDescription: thumbnailPromptDescription,
                            images: promptImages,
                            forProfileID: itemProfile.id
                        )
                        selectedPresetID = created.id
                        showSavePresetSheet = false
                    } catch {
                        savePresetError = error.localizedDescription
                    }
                }
            )
        }
        .sheet(isPresented: $showDeletePresetSheet) {
            DeleteThumbnailPresetSheet(
                presets: itemProfile.thumbnailPromptPresets,
                selectedID: $presetIDToDelete,
                onDelete: { id in
                    appState.deleteThumbnailPreset(id: id, forProfileID: itemProfile.id)
                    if selectedPresetID == id {
                        selectedPresetID = nil
                    }
                    showDeletePresetSheet = false
                }
            )
        }
        .sheet(item: $renamePresetTarget) { target in
            RenameQueuePresetSheet(
                sectionTitle: target.sectionTitle,
                profileName: itemProfile.name,
                presetName: $renamePresetName,
                errorMessage: $renamePresetError,
                onRename: {
                    do {
                        switch target {
                        case .videoTitle(let id):
                            _ = try appState.renameVideoTitlePreset(id: id, newName: renamePresetName, forProfileID: itemProfile.id)
                        case .thumbnailPrompt(let id):
                            _ = try appState.renameThumbnailPreset(id: id, newName: renamePresetName, forProfileID: itemProfile.id)
                        case .tags(let id):
                            _ = try appState.renameVideoTagsPreset(id: id, newName: renamePresetName, forProfileID: itemProfile.id)
                        case .videoDescription(let id):
                            _ = try appState.renameVideoDescriptionPreset(id: id, newName: renamePresetName, forProfileID: itemProfile.id)
                        }
                        renamePresetTarget = nil
                    } catch {
                        renamePresetError = error.localizedDescription
                    }
                }
            )
        }
        .sheet(isPresented: $showSaveDescriptionPresetSheet) {
            let validation = YouTubeDescriptionValidator.validate(descriptionText)
            SaveVideoDescriptionPresetSheet(
                presetName: $newDescriptionPresetName,
                errorMessage: $saveDescriptionPresetError,
                profileName: itemProfile.name,
                illegalTextWarning: validation.hasIllegalText ? validation.summaryMessage : nil,
                onSave: {
                    do {
                        let created = try appState.saveVideoDescriptionPreset(
                            name: newDescriptionPresetName,
                            descriptionText: descriptionText,
                            forProfileID: itemProfile.id
                        )
                        selectedDescriptionPresetID = created.id
                        showSaveDescriptionPresetSheet = false
                    } catch {
                        saveDescriptionPresetError = error.localizedDescription
                    }
                }
            )
        }
        .sheet(isPresented: $showDeleteDescriptionPresetSheet) {
            DeleteVideoDescriptionPresetSheet(
                presets: itemProfile.videoDescriptionPresets,
                selectedID: $descriptionPresetIDToDelete,
                onDelete: { id in
                    appState.deleteVideoDescriptionPreset(id: id, forProfileID: itemProfile.id)
                    if selectedDescriptionPresetID == id {
                        selectedDescriptionPresetID = nil
                    }
                    showDeleteDescriptionPresetSheet = false
                }
            )
        }
        .sheet(isPresented: $showSaveTagsPresetSheet) {
            SaveVideoTagsPresetSheet(
                presetName: $newTagsPresetName,
                errorMessage: $saveTagsPresetError,
                profileName: itemProfile.name,
                tagCount: parsedTags(from: tagsText).count,
                onSave: {
                    do {
                        let created = try appState.saveVideoTagsPreset(
                            name: newTagsPresetName,
                            tags: parsedTags(from: tagsText),
                            forProfileID: itemProfile.id
                        )
                        selectedTagsPresetID = created.id
                        showSaveTagsPresetSheet = false
                    } catch {
                        saveTagsPresetError = error.localizedDescription
                    }
                }
            )
        }
        .sheet(isPresented: $showDeleteTagsPresetSheet) {
            DeleteVideoTagsPresetSheet(
                presets: itemProfile.videoTagsPresets,
                selectedID: $tagsPresetIDToDelete,
                onDelete: { id in
                    appState.deleteVideoTagsPreset(id: id, forProfileID: itemProfile.id)
                    if selectedTagsPresetID == id {
                        selectedTagsPresetID = nil
                    }
                    showDeleteTagsPresetSheet = false
                }
            )
        }
        .sheet(isPresented: $showAIMetadataDraftSheet) {
            AIMetadataDraftEditorSheet(
                initialTitle: item.aiDraftTitle ?? item.title,
                initialDescription: item.aiDraftDescription ?? item.description,
                initialSynopsis: item.aiDraftSynopsis ?? item.thumbnailPromptConcept ?? "",
                initialTranscript: item.transcript ?? "",
                currentMetadataPrompt: { appState.effectiveMetadataDraftPrompt },
                onSaveGlobalMetadataPrompt: { newPrompt in
                    appState.setGlobalMetadataDraftPrompt(newPrompt)
                },
                onSetVideoTitle: { newTitle in
                    title = YouTubeTitleValidator.clamp(newTitle)
                },
                onSetVideoDescription: { newDesc in
                    descriptionText = newDesc
                },
                onAppendSynopsisToThumbnailPrompt: { synopsis in
                    let trimmed = synopsis.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    let existing = thumbnailPromptDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                    if existing.isEmpty {
                        thumbnailPromptDescription = trimmed
                    } else {
                        thumbnailPromptDescription = existing + "\n\n" + trimmed
                    }
                },
                onSaveAIDrafts: { dTitle, dDesc, dSynopsis, dTranscript in
                    Task {
                        var updated = item
                        updated.aiDraftTitle = dTitle
                        updated.aiDraftDescription = dDesc
                        updated.aiDraftSynopsis = dSynopsis
                        updated.transcript = dTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : dTranscript
                        try? await appState.uploadQueueManager.updateItem(updated)
                    }
                }
            )
        }
        .sheet(isPresented: $showAutoThumbnailPromptSheet) {
            let provider = appState.effectiveAIProvider(for: itemProfile)
                ?? itemProfile.preferredAIProvider
                ?? .gemini
            AutoThumbnailPromptEditorSheet(
                provider: provider,
                profileName: itemProfile.name,
                initialPrompt: appState.effectiveAutoThumbnailPrompt(for: provider, profile: itemProfile, item: item),
                allowThisVideoOnly: true,
                onApplyThisVideoOnly: { newPrompt in
                    Task {
                        var updated = item
                        var map = updated.customAutoThumbnailPrompts ?? [:]
                        map[provider.rawValue] = newPrompt
                        updated.customAutoThumbnailPrompts = map
                        try? await appState.uploadQueueManager.updateItem(updated)
                    }
                },
                onApplyProfileFuture: { newPrompt in
                    appState.setProfileAutoThumbnailPrompt(newPrompt, for: provider, profileID: itemProfile.id)
                },
                onApplyGlobalFuture: { newPrompt in
                    appState.setGlobalAutoThumbnailPrompt(newPrompt, for: provider)
                }
            )
        }
        .alert(
            "Aspect Ratio Warning",
            isPresented: Binding(
                get: { pendingAspectRatioThumbnail != nil },
                set: { if !$0 { pendingAspectRatioThumbnail = nil } }
            ),
            presenting: pendingAspectRatioThumbnail
        ) { candidate in
            Button("Cancel", role: .cancel) {
                pendingAspectRatioThumbnail = nil
            }
            Button("OK") {
                pendingAspectRatioThumbnail = nil
                continueThumbnailImageImport(candidate)
            }
        } message: { candidate in
            Text("The aspect ratio is not 16x9 aspect ratio (\(candidate.width)×\(candidate.height)). Do you want to continue?")
        }
        .sheet(item: $pendingOversizedThumbnail) { candidate in
            OversizedPromptImagesSheet(
                oversizedFilenames: ["\(candidate.url.lastPathComponent) (\(candidate.width)×\(candidate.height))"],
                secondaryButtonTitle: "Import As-is",
                detailText: "Choose \"Reduce\" to proportionally scale this image to fit inside 1280×1280 and save a \"_reduced\" copy in the video's folder, or \"Import As-is\" to use the whole file unreduced.",
                onReduce: {
                    pendingOversizedThumbnail = nil
                    startReducingThumbnailImage(candidate)
                },
                onIgnore: {
                    pendingOversizedThumbnail = nil
                    commitThumbnailImage(rawData: candidate.rawData, sourceFilePath: candidate.url.path)
                }
            )
        }
        .sheet(item: $pendingOversizedImport) { batch in
            OversizedPromptImagesSheet(
                oversizedFilenames: batch.oversizedFilenames,
                secondaryButtonTitle: "Ignore",
                detailText: "Choose \"Reduce\" to proportionally scale \(batch.oversizedFilenames.count == 1 ? "this image" : "these images") to fit inside 1280×1280 and save \"_reduced\" copies in the video's folder, or \"Ignore\" to skip \(batch.oversizedFilenames.count == 1 ? "it" : "them").",
                onReduce: {
                    pendingOversizedImport = nil
                    startReducingPromptImages(batch)
                },
                onIgnore: {
                    pendingOversizedImport = nil
                    ignoreOversizedAndCommitValid(batch)
                }
            )
        }
        .sheet(isPresented: $isReducingPromptImages) {
            ReducePromptImagesProgressSheet(
                completedCount: reductionCompletedCount,
                totalCount: reductionTotalCount,
                currentFilename: reductionCurrentFilename,
                onCancel: {
                    cancelPromptImageReduction()
                }
            )
        }
        .alert(
            "Maximum 10 Prompt Images",
            isPresented: Binding(
                get: { tenImageLimitWarningMessage != nil },
                set: { if !$0 { tenImageLimitWarningMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                tenImageLimitWarningMessage = nil
            }
        } message: {
            Text(tenImageLimitWarningMessage ?? "")
        }
        .alert(
            "Delete Generated Image?",
            isPresented: Binding(
                get: { pendingDeleteGeneratedVariation != nil },
                set: { if !$0 { pendingDeleteGeneratedVariation = nil } }
            ),
            presenting: pendingDeleteGeneratedVariation
        ) { target in
            Button("Delete", role: .destructive) {
                let filename = target.filename
                pendingDeleteGeneratedVariation = nil
                deleteGeneratedVariation(filename)
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteGeneratedVariation = nil
            }
        } message: { target in
            Text("Delete \"\(target.filename)\" from disk? This cannot be undone.")
        }
    }

    // MARK: - Video Title Section (Per-Profile Presets + Default)

    private var videoTitleSection: some View {
        let presets = itemProfile.videoTitlePresets
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label("Video Title", systemImage: "textformat")
                    .font(.subheadline.bold())

                Spacer(minLength: 12)

                Toggle("Default", isOn: Binding(
                    get: {
                        guard let selectedID = selectedTitlePresetID else { return false }
                        return itemProfile.defaultVideoTitlePresetID == selectedID
                    },
                    set: { isDefault in
                        guard let selectedID = selectedTitlePresetID else { return }
                        if isDefault {
                            appState.setDefaultVideoTitlePresetID(selectedID, forProfileID: itemProfile.id)
                        } else if itemProfile.defaultVideoTitlePresetID == selectedID {
                            appState.setDefaultVideoTitlePresetID(nil, forProfileID: itemProfile.id)
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(selectedTitlePresetID == nil)
                .help("Automatically use this video title preset for future recordings in \"\(itemProfile.name)\"")

                Menu {
                    ForEach(presets) { preset in
                        Button {
                            applyTitlePreset(preset)
                        } label: {
                            HStack {
                                Text(preset.name + (itemProfile.defaultVideoTitlePresetID == preset.id ? " (Default)" : ""))
                                if selectedTitlePresetID == preset.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    if !presets.isEmpty {
                        Divider()
                    }

                    Button("Save Preset...") {
                        newTitlePresetName = QueuePresetNameGenerator.nextUniqueName(
                            prefix: "Video Title",
                            existingNames: presets.map(\.name)
                        )
                        saveTitlePresetError = nil
                        showSaveTitlePresetSheet = true
                    }

                    Button("Rename this preset...") {
                        if let id = selectedTitlePresetID,
                           let current = presets.first(where: { $0.id == id }) {
                            renamePresetName = current.name
                            renamePresetError = nil
                            renamePresetTarget = .videoTitle(id)
                        }
                    }
                    .disabled(selectedTitlePresetID == nil || !presets.contains(where: { $0.id == selectedTitlePresetID }))

                    Button("Delete Preset...") {
                        titlePresetIDToDelete = selectedTitlePresetID ?? presets.first?.id
                        showDeleteTitlePresetSheet = true
                    }
                    .disabled(presets.isEmpty)

                    Divider()

                    Button("Save to text file...") {
                        saveSectionTextToFile(title, defaultFilename: "video-title.txt")
                    }

                    Button("Load from text file...") {
                        loadSectionTextFromFile(
                            maxChars: YouTubeTitleValidator.maxCharacters,
                            fieldName: "Video Title"
                        ) { loaded in
                            title = YouTubeTitleValidator.clamp(loaded)
                        }
                    }
                } label: {
                    if let activeTitlePresetName {
                        Label("Preset: \(activeTitlePresetName)", systemImage: "slider.horizontal.3")
                    } else {
                        Label("Preset", systemImage: "slider.horizontal.3")
                    }
                }
                .menuStyle(.borderedButton)
                .fixedSize()
            }

            TextField("Video Title (leave empty to use filename on upload)", text: $title)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Text("\(title.count) / \(YouTubeTitleValidator.maxCharacters) chars")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(title.count >= YouTubeTitleValidator.maxCharacters ? .red : .secondary)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
        )
    }

    private func applyTitlePreset(_ preset: VideoTitlePreset) {
        selectedTitlePresetID = preset.id
        title = YouTubeTitleValidator.clamp(preset.titleText)
    }

    // MARK: - Video Content Description Section (Live YouTube Validation + Per-Profile Presets)

    private var videoContentDescriptionSection: some View {
        let validation = YouTubeDescriptionValidator.validate(descriptionText)
        let presets = itemProfile.videoDescriptionPresets
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label("Video Content Description", systemImage: "text.alignleft")
                    .font(.subheadline.bold())

                Spacer(minLength: 12)

                Toggle("Default", isOn: Binding(
                    get: {
                        guard let selectedID = selectedDescriptionPresetID else { return false }
                        return itemProfile.defaultVideoDescriptionPresetID == selectedID
                    },
                    set: { isDefault in
                        guard let selectedID = selectedDescriptionPresetID else { return }
                        if isDefault {
                            appState.setDefaultVideoDescriptionPresetID(selectedID, forProfileID: itemProfile.id)
                        } else if itemProfile.defaultVideoDescriptionPresetID == selectedID {
                            appState.setDefaultVideoDescriptionPresetID(nil, forProfileID: itemProfile.id)
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(selectedDescriptionPresetID == nil)
                .help("Automatically use this description preset for future recordings in \"\(itemProfile.name)\"")

                Menu {
                    ForEach(presets) { preset in
                        Button {
                            applyDescriptionPreset(preset)
                        } label: {
                            HStack {
                                Text(preset.name + (itemProfile.defaultVideoDescriptionPresetID == preset.id ? " (Default)" : ""))
                                if selectedDescriptionPresetID == preset.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    if !presets.isEmpty {
                        Divider()
                    }

                    Button("Save Preset...") {
                        newDescriptionPresetName = QueuePresetNameGenerator.nextUniqueName(
                            prefix: "Video Content Description",
                            existingNames: presets.map(\.name)
                        )
                        saveDescriptionPresetError = nil
                        showSaveDescriptionPresetSheet = true
                    }

                    Button("Rename this preset...") {
                        if let id = selectedDescriptionPresetID,
                           let current = presets.first(where: { $0.id == id }) {
                            renamePresetName = current.name
                            renamePresetError = nil
                            renamePresetTarget = .videoDescription(id)
                        }
                    }
                    .disabled(selectedDescriptionPresetID == nil || !presets.contains(where: { $0.id == selectedDescriptionPresetID }))

                    Button("Delete Preset...") {
                        descriptionPresetIDToDelete = selectedDescriptionPresetID ?? presets.first?.id
                        showDeleteDescriptionPresetSheet = true
                    }
                    .disabled(presets.isEmpty)

                    Divider()

                    Button("Save to text file...") {
                        saveSectionTextToFile(descriptionText, defaultFilename: "video-description.txt")
                    }

                    Button("Load from text file...") {
                        loadSectionTextFromFile(
                            maxChars: YouTubeDescriptionValidator.maxUTF8Bytes,
                            fieldName: "Video Content Description"
                        ) { loaded in
                            descriptionText = loaded
                        }
                    }
                } label: {
                    if let activeDescriptionPresetName {
                        Label("Preset: \(activeDescriptionPresetName)", systemImage: "slider.horizontal.3")
                    } else {
                        Label("Preset", systemImage: "slider.horizontal.3")
                    }
                }
                .menuStyle(.borderedButton)
                .fixedSize()
            }

            VerticalResizableBox(initialHeight: 130, minHeight: 80, maxHeight: 480) {
                YouTubeHighlightedTextEditor(text: $descriptionText)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(
                        validation.hasIllegalText ? Color.yellow.opacity(0.9) : Color.secondary.opacity(0.35),
                        lineWidth: validation.hasIllegalText ? 1.5 : 1
                    )
            )

            if validation.hasIllegalText {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .font(.callout)
                    Text(validation.summaryMessage)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(8)
                .background(Color.yellow.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.yellow.opacity(0.6), lineWidth: 1)
                )
            }

            HStack {
                Spacer()
                Text("\(descriptionText.count) / \(YouTubeDescriptionValidator.maxUTF8Bytes) chars")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(
                        (descriptionText.count > YouTubeDescriptionValidator.maxUTF8Bytes
                            || validation.utf8ByteCount > YouTubeDescriptionValidator.maxUTF8Bytes)
                            ? .red : .secondary
                    )
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
        )
    }

    private func applyDescriptionPreset(_ preset: VideoDescriptionPreset) {
        selectedDescriptionPresetID = preset.id
        descriptionText = preset.descriptionText
    }

    // MARK: - Section 9: Tags Section (Per-Profile Presets + Default)

    private func parsedTags(from raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var tagsSection: some View {
        let presets = itemProfile.videoTagsPresets
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label("Tags", systemImage: "tag")
                    .font(.subheadline.bold())

                Spacer(minLength: 12)

                Toggle("Default", isOn: Binding(
                    get: {
                        guard let selectedID = selectedTagsPresetID else { return false }
                        return itemProfile.defaultVideoTagsPresetID == selectedID
                    },
                    set: { isDefault in
                        guard let selectedID = selectedTagsPresetID else { return }
                        if isDefault {
                            appState.setDefaultVideoTagsPresetID(selectedID, forProfileID: itemProfile.id)
                        } else if itemProfile.defaultVideoTagsPresetID == selectedID {
                            appState.setDefaultVideoTagsPresetID(nil, forProfileID: itemProfile.id)
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(selectedTagsPresetID == nil)
                .help("Automatically use this tags preset for future recordings in \"\(itemProfile.name)\"")

                Menu {
                    ForEach(presets) { preset in
                        Button {
                            applyTagsPreset(preset)
                        } label: {
                            HStack {
                                Text(preset.name + (itemProfile.defaultVideoTagsPresetID == preset.id ? " (Default)" : ""))
                                if selectedTagsPresetID == preset.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    if !presets.isEmpty {
                        Divider()
                    }

                    Button("Save Preset...") {
                        newTagsPresetName = QueuePresetNameGenerator.nextUniqueName(
                            prefix: "Tags",
                            existingNames: presets.map(\.name)
                        )
                        saveTagsPresetError = nil
                        showSaveTagsPresetSheet = true
                    }

                    Button("Rename this preset...") {
                        if let id = selectedTagsPresetID,
                           let current = presets.first(where: { $0.id == id }) {
                            renamePresetName = current.name
                            renamePresetError = nil
                            renamePresetTarget = .tags(id)
                        }
                    }
                    .disabled(selectedTagsPresetID == nil || !presets.contains(where: { $0.id == selectedTagsPresetID }))

                    Button("Delete Preset...") {
                        tagsPresetIDToDelete = selectedTagsPresetID ?? presets.first?.id
                        showDeleteTagsPresetSheet = true
                    }
                    .disabled(presets.isEmpty)

                    Divider()

                    Button("Save to text file...") {
                        saveSectionTextToFile(tagsText, defaultFilename: "video-tags.txt")
                    }

                    Button("Load from text file...") {
                        loadSectionTextFromFile(maxChars: nil, fieldName: "Tags") { loaded in
                            tagsText = loaded.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                } label: {
                    if let activeTagsPresetName {
                        Label("Preset: \(activeTagsPresetName)", systemImage: "slider.horizontal.3")
                    } else {
                        Label("Preset", systemImage: "slider.horizontal.3")
                    }
                }
                .menuStyle(.borderedButton)
                .fixedSize()
            }

            TextField("Tags (comma separated)", text: $tagsText)
                .textFieldStyle(.roundedBorder)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
        )
    }

    private func applyTagsPreset(_ preset: VideoTagsPreset) {
        selectedTagsPresetID = preset.id
        tagsText = preset.tags.joined(separator: ", ")
    }

    // MARK: - Section 7: AI Thumbnail Prompt UI

    private var aiThumbnailPromptSection: some View {
        let _ = promptImagesRevision
        let presets = itemProfile.thumbnailPromptPresets
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("AI Thumbnail Prompt", systemImage: "wand.and.stars")
                    .font(.subheadline.bold())

                Spacer(minLength: 12)

                Toggle("Default", isOn: Binding(
                    get: {
                        guard let selectedID = selectedPresetID else { return false }
                        return itemProfile.defaultThumbnailPresetID == selectedID
                    },
                    set: { isDefault in
                        guard let selectedID = selectedPresetID else { return }
                        if isDefault {
                            appState.setDefaultThumbnailPresetID(selectedID, forProfileID: itemProfile.id)
                        } else if itemProfile.defaultThumbnailPresetID == selectedID {
                            appState.setDefaultThumbnailPresetID(nil, forProfileID: itemProfile.id)
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(selectedPresetID == nil)
                .help("Automatically use this AI thumbnail prompt preset for future recordings in \"\(itemProfile.name)\"")

                Menu {
                    ForEach(presets) { preset in
                        Button {
                            applyPreset(preset)
                        } label: {
                            HStack {
                                Text(preset.name + (itemProfile.defaultThumbnailPresetID == preset.id ? " (Default)" : ""))
                                if selectedPresetID == preset.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    if !presets.isEmpty {
                        Divider()
                    }

                    Button("Save Preset...") {
                        newPresetName = QueuePresetNameGenerator.nextUniqueName(
                            prefix: "AI Thumbnail Prompt",
                            existingNames: presets.map(\.name)
                        )
                        savePresetError = nil
                        showSavePresetSheet = true
                    }

                    Button("Rename this preset...") {
                        if let id = selectedPresetID,
                           let current = presets.first(where: { $0.id == id }) {
                            renamePresetName = current.name
                            renamePresetError = nil
                            renamePresetTarget = .thumbnailPrompt(id)
                        }
                    }
                    .disabled(selectedPresetID == nil || !presets.contains(where: { $0.id == selectedPresetID }))

                    Button("Delete Preset...") {
                        presetIDToDelete = selectedPresetID ?? presets.first?.id
                        showDeletePresetSheet = true
                    }
                    .disabled(presets.isEmpty)

                    Divider()

                    Button("Save to text file...") {
                        saveSectionTextToFile(thumbnailPromptDescription, defaultFilename: "ai-thumbnail-prompt.txt")
                    }

                    Button("Load from text file...") {
                        loadSectionTextFromFile(maxChars: nil, fieldName: "AI Thumbnail Prompt") { loaded in
                            thumbnailPromptDescription = loaded
                        }
                    }
                } label: {
                    if let activePresetName {
                        Label("Preset: \(activePresetName)", systemImage: "slider.horizontal.3")
                    } else {
                        Label("Preset", systemImage: "slider.horizontal.3")
                    }
                }
                .menuStyle(.borderedButton)
                .fixedSize()
            }

            // 7a & 7b: Expandable multi-line Thumbnail Description text block
            Text("Thumbnail description for AI generation prompt")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            ResizablePlainTextEditor(
                text: $thumbnailPromptDescription,
                placeholder: "Describe your thumbnail layout, text, and colors (refer to images below as Image 1, Image 2, etc.)...",
                initialHeight: 90,
                minHeight: 60,
                maxHeight: 360
            )

            // 7c: Horizontally scrollable Prompt Images (1..10) + Add Image placeholder
            HStack {
                Text("Prompt Images (\(promptImages.count)/\(ThumbnailPromptImageRef.maxAllowedCount))")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Max image size: 1280×1280")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Array(promptImages.enumerated()), id: \.element.id) { index, imgRef in
                        PromptImageCardView(
                            number: index + 1,
                            imageRef: imgRef,
                            isHovered: hoveredPromptImageID == imgRef.id,
                            onHoverChanged: { hovering in
                                if hovering {
                                    hoveredPromptImageID = imgRef.id
                                } else if hoveredPromptImageID == imgRef.id {
                                    hoveredPromptImageID = nil
                                }
                            },
                            onRemove: {
                                removePromptImage(at: index)
                            },
                            onRelinkMissing: {
                                relinkMissingPromptImage(at: index)
                            }
                        )
                    }

                    if promptImages.count < ThumbnailPromptImageRef.maxAllowedCount {
                        Button {
                            addPromptImagesFromPicker()
                        } label: {
                            VStack(spacing: 5) {
                                Image(systemName: "plus")
                                    .font(.title3.weight(.semibold))
                                Text("Add Image")
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(.secondary)
                            .frame(width: 120, height: 68)
                            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
                                    .foregroundStyle(Color.secondary.opacity(0.45))
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                        .help("Add prompt reference images (select multiple files, up to 10 images, max 1280×1280)")
                    }
                }
                .padding(.vertical, 2)
            }

            // Full file path (or old filename when missing) shown below the image on hover
            hoveredImageCaptionView

            // 7g: Generate AI Thumbnail button (⌘G) + Variations to generate (1..5) popup
            HStack(spacing: 12) {
                Button {
                    runGenerateThumbnail()
                } label: {
                    HStack(spacing: 6) {
                        Label("Generate AI Thumbnail", systemImage: "sparkles")
                            .fontWeight(.semibold)
                        Text("⌘G")
                            .font(.caption.weight(.semibold))
                            .opacity(0.85)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("g", modifiers: [.command])
                .disabled(item.status == .generatingThumbnail || item.status == .uploading)

                Picker("Variations to generate:", selection: $thumbnailVariationCount) {
                    ForEach(1...5, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                }
                .frame(width: 210)

                if item.status == .generatingThumbnail {
                    ProgressView()
                        .controlSize(.small)
                    Text("Generating \(thumbnailVariationCount) thumbnail\(thumbnailVariationCount == 1 ? "" : "s")...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .padding(.top, 2)

            // Horizontally scrollable AI Generated Thumbnails strip (click to select & download into recording folder)
            if !generatedVariationImages.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("AI Generated Thumbnails (click to select & save to recording folder)")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(spacing: 10) {
                            ForEach(Array(generatedVariationImages.enumerated()), id: \.element.filename) { idx, entry in
                                let isSelected = (item.localThumbnailFilename == entry.filename)
                                let isHovered = (hoveredGeneratedVariationFilename == entry.filename)
                                Button {
                                    selectGeneratedVariation(entry.filename)
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(nsImage: entry.image)
                                            .resizable()
                                            .aspectRatio(16 / 9, contentMode: .fill)
                                            .frame(width: 160, height: 90)
                                            .clipped()

                                        Text("#\(idx + 1)")
                                            .font(.caption2.bold().monospacedDigit())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                                            .padding(4)
                                    }
                                    .frame(width: 160, height: 90)
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: isSelected ? 2.5 : 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .overlay(alignment: .topTrailing) {
                                    if isHovered {
                                        Button {
                                            pendingDeleteGeneratedVariation = PendingDeleteGeneratedThumbnail(
                                                filename: entry.filename,
                                                filePath: entry.filePath
                                            )
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 16, weight: .bold))
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, Color.black.opacity(0.78))
                                        }
                                        .buttonStyle(.plain)
                                        .padding(4)
                                        .help("Delete Generated Image")
                                    }
                                }
                                .onHover { hovering in
                                    if hovering {
                                        hoveredGeneratedVariationFilename = entry.filename
                                    } else if hoveredGeneratedVariationFilename == entry.filename {
                                        hoveredGeneratedVariationFilename = nil
                                    }
                                }
                                .help(entry.filePath)
                                .contextMenu {
                                    Button("Delete Generated Image...", role: .destructive) {
                                        pendingDeleteGeneratedVariation = PendingDeleteGeneratedThumbnail(
                                            filename: entry.filename,
                                            filePath: entry.filePath
                                        )
                                    }
                                    Divider()
                                    Button("Reveal In Finder...") {
                                        revealGeneratedVariationInFinder(entry.filename)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    if let hoveredName = hoveredGeneratedVariationFilename,
                       let match = generatedVariationImages.first(where: { $0.filename == hoveredName }) {
                        Text(match.filePath)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                    } else {
                        Text("Hover a generated thumbnail to view its file path or delete it.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                    }

                    if let thumbnailSavedBanner {
                        Text(thumbnailSavedBanner)
                            .font(.caption2)
                            .foregroundStyle(.green)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var hoveredImageCaptionView: some View {
        if let hoveredID = hoveredPromptImageID,
           let idx = promptImages.firstIndex(where: { $0.id == hoveredID }) {
            let ref = promptImages[idx]
            if ref.existsOnDisk {
                Text(ref.filePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .font(.caption2)
                    Text("Missing file: \(ref.oldFilename) — click image to locate replacement")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
            }
        } else if !promptImages.isEmpty {
            Text("Hover an image to view its file path or remove it.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
        }
    }

    private func applyPreset(_ preset: ThumbnailPromptPreset) {
        selectedPresetID = preset.id
        thumbnailPromptDescription = preset.promptDescription
        promptImages = Array(preset.images.prefix(ThumbnailPromptImageRef.maxAllowedCount))
        promptImagesRevision &+= 1
        actionError = nil
    }

    private func addPromptImagesFromPicker() {
        let remainingSlots = ThumbnailPromptImageRef.maxAllowedCount - promptImages.count
        guard remainingSlots > 0 else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Prompt Images"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        evaluateSelectedPromptImageURLs(
            panel.urls,
            maxToAccept: remainingSlots,
            relinkIndex: nil
        )
    }

    private func evaluateSelectedPromptImageURLs(
        _ selectedURLs: [URL],
        maxToAccept: Int,
        relinkIndex: Int?
    ) {
        let acceptedURLs = Array(selectedURLs.prefix(maxToAccept))
        let ignoredOverflowCount = max(0, selectedURLs.count - acceptedURLs.count)

        var candidates: [PromptImageImportCandidate] = []
        var oversizedFilenames: [String] = []
        var unreadableNames: [String] = []

        for url in acceptedURLs {
            let started = url.startAccessingSecurityScopedResource()
            defer {
                if started { url.stopAccessingSecurityScopedResource() }
            }
            guard let rawData = try? Data(contentsOf: url),
                  !rawData.isEmpty,
                  let dims = ThumbnailImageProcessor.pixelDimensions(of: rawData) else {
                unreadableNames.append(url.lastPathComponent)
                continue
            }
            let bookmark = try? BookmarkHelper.createBookmark(for: url)
            if dims.width > ThumbnailPromptImageRef.maxPixelWidth || dims.height > ThumbnailPromptImageRef.maxPixelHeight {
                candidates.append(.oversized(url: url, bookmark: bookmark, width: dims.width, height: dims.height))
                oversizedFilenames.append("\(url.lastPathComponent) (\(dims.width)×\(dims.height))")
            } else {
                candidates.append(.valid(ThumbnailPromptImageRef(filePath: url.path, bookmark: bookmark)))
            }
        }

        if !unreadableNames.isEmpty {
            actionError = "Could not read image file(s): \(unreadableNames.joined(separator: ", "))"
        }

        if !oversizedFilenames.isEmpty {
            pendingOversizedImport = PendingOversizedPromptImport(
                candidates: candidates,
                oversizedFilenames: oversizedFilenames,
                ignoredOverflowCount: ignoredOverflowCount,
                relinkIndex: relinkIndex
            )
            return
        }

        // All accepted images already fit within 1280x1280
        commitImportedPromptRefs(
            candidates.compactMap { candidate in
                if case .valid(let ref) = candidate { return ref }
                return nil
            },
            relinkIndex: relinkIndex
        )
        presentTenLimitWarningIfNeeded(ignoredCount: ignoredOverflowCount)
    }

    private func commitImportedPromptRefs(_ refs: [ThumbnailPromptImageRef], relinkIndex: Int?) {
        guard !refs.isEmpty else { return }
        if let slot = relinkIndex, promptImages.indices.contains(slot), let first = refs.first {
            var updated = first
            updated.id = promptImages[slot].id
            promptImages[slot] = updated
        } else {
            let space = max(0, ThumbnailPromptImageRef.maxAllowedCount - promptImages.count)
            promptImages.append(contentsOf: refs.prefix(space))
        }
        actionError = nil
        promptImagesRevision &+= 1
    }

    private func ignoreOversizedAndCommitValid(_ batch: PendingOversizedPromptImport) {
        let validRefs = batch.candidates.compactMap { candidate -> ThumbnailPromptImageRef? in
            if case .valid(let ref) = candidate { return ref }
            return nil
        }
        commitImportedPromptRefs(validRefs, relinkIndex: batch.relinkIndex)
        presentTenLimitWarningIfNeeded(ignoredCount: batch.ignoredOverflowCount)
    }

    private func startReducingPromptImages(_ batch: PendingOversizedPromptImport) {
        let oversizedTotal = batch.candidates.reduce(into: 0) { count, candidate in
            if case .oversized = candidate { count += 1 }
        }
        guard oversizedTotal > 0 else {
            ignoreOversizedAndCommitValid(batch)
            return
        }

        reductionTask?.cancel()
        reductionCompletedCount = 0
        reductionTotalCount = oversizedTotal
        reductionCurrentFilename = ""
        isReducingPromptImages = true

        let itemSnapshot = buildEditedItem()
        let folderBookmark = itemProfile.outputFolderBookmark

        reductionTask = Task { @MainActor in
            var writtenReducedURLs: [URL] = []
            var resolvedRefs: [ThumbnailPromptImageRef] = []

            do {
                for candidate in batch.candidates {
                    try Task.checkCancellation()
                    switch candidate {
                    case .valid(let ref):
                        resolvedRefs.append(ref)
                    case .oversized(let url, let bookmark, _, _):
                        reductionCurrentFilename = url.lastPathComponent
                        let saved = try await appState.uploadQueueManager.saveReducedPromptImage(
                            sourceURL: url,
                            sourceBookmark: bookmark,
                            forItem: itemSnapshot,
                            outputFolderBookmark: folderBookmark
                        )
                        writtenReducedURLs.append(saved.savedURL)
                        resolvedRefs.append(saved.ref)
                        reductionCompletedCount += 1
                    }
                }
                try Task.checkCancellation()

                isReducingPromptImages = false
                reductionTask = nil
                commitImportedPromptRefs(resolvedRefs, relinkIndex: batch.relinkIndex)
                presentTenLimitWarningIfNeeded(ignoredCount: batch.ignoredOverflowCount)
            } catch is CancellationError {
                // User cancelled: roll back any _reduced files written in this batch and cancel all imports
                for url in writtenReducedURLs {
                    try? FileManager.default.removeItem(at: url)
                }
                isReducingPromptImages = false
                reductionTask = nil
            } catch {
                for url in writtenReducedURLs {
                    try? FileManager.default.removeItem(at: url)
                }
                isReducingPromptImages = false
                reductionTask = nil
                actionError = "Failed to reduce image: \(error.localizedDescription)"
            }
        }
    }

    private func cancelPromptImageReduction() {
        reductionTask?.cancel()
    }

    private func presentTenLimitWarningIfNeeded(ignoredCount: Int) {
        guard ignoredCount > 0 else { return }
        tenImageLimitWarningMessage = "The first \(ThumbnailPromptImageRef.maxAllowedCount) prompt images have been imported, and \(ignoredCount) additional file\(ignoredCount == 1 ? " has" : "s have") been ignored."
    }

    private func removePromptImage(at index: Int) {
        guard promptImages.indices.contains(index) else { return }
        let removedID = promptImages[index].id
        promptImages.remove(at: index)
        if hoveredPromptImageID == removedID {
            hoveredPromptImageID = nil
        }
        promptImagesRevision &+= 1
    }

    private func relinkMissingPromptImage(at index: Int) {
        guard promptImages.indices.contains(index) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Locate Image"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        evaluateSelectedPromptImageURLs([url], maxToAccept: 1, relinkIndex: index)
    }

    @ViewBuilder
    private func aiProgressStatusIcon(isWorking: Bool, isCompleted: Bool) -> some View {
        Group {
            if isWorking {
                ProgressView()
                    .controlSize(.mini)
            } else if isCompleted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .help("Completed")
            } else {
                Image(systemName: "circle")
                    .foregroundStyle(.secondary.opacity(0.65))
                    .help("Incomplete")
            }
        }
        .frame(width: 16, height: 16, alignment: .center)
    }

    private var scheduledReleaseDateSection: some View {
        let minFuture = Date().addingTimeInterval(60)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label("Release Date & Time", systemImage: "calendar.badge.clock")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                DatePicker(
                    "",
                    selection: Binding(
                        get: { max(minFuture, scheduledPublishAt) },
                        set: { newDate in
                            let clamped = max(Date().addingTimeInterval(60), newDate)
                            scheduledPublishAt = clamped
                            syncOffsetsFromScheduledDate(clamped)
                        }
                    ),
                    in: minFuture...,
                    displayedComponents: [.date]
                )
                .labelsHidden()
                .datePickerStyle(.compact)

                DatePicker(
                    "",
                    selection: Binding(
                        get: { max(minFuture, scheduledPublishAt) },
                        set: { newDate in
                            let clamped = max(Date().addingTimeInterval(60), newDate)
                            scheduledPublishAt = clamped
                            syncOffsetsFromScheduledDate(clamped)
                        }
                    ),
                    in: minFuture...,
                    displayedComponents: [.hourAndMinute]
                )
                .labelsHidden()
                .datePickerStyle(.compact)

                Spacer()
            }

            HStack(spacing: 10) {
                Text("From upload time:")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                releaseOffsetField(label: "Days", value: releaseDays, range: 0...365) { newDays in
                    releaseDays = newDays
                    applyOffsetsToScheduledDate()
                }

                releaseOffsetField(label: "Hours", value: releaseHours, range: 0...23) { newHours in
                    releaseHours = newHours
                    applyOffsetsToScheduledDate()
                }

                releaseOffsetField(label: "Min", value: releaseMinutes, range: 0...59) { newMin in
                    releaseMinutes = newMin
                    applyOffsetsToScheduledDate()
                }

                Spacer()

                Text("Min 1 min")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    private func releaseOffsetField(
        label: String,
        value: Int,
        range: ClosedRange<Int>,
        onChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            QueueNumericStepperField(value: value, range: range, onChange: onChange)
                .frame(width: 48, height: 22)
        }
    }

    private func applyOffsetsToScheduledDate() {
        var totalMinutes = (releaseDays * 24 * 60) + (releaseHours * 60) + releaseMinutes
        if totalMinutes < 1 {
            totalMinutes = 1
            releaseDays = 0
            releaseHours = 0
            releaseMinutes = 1
        }
        scheduledPublishAt = Date().addingTimeInterval(TimeInterval(totalMinutes * 60))
    }

    private func syncOffsetsFromScheduledDate(_ date: Date) {
        let deltaMinutes = max(1, Int(ceil(date.timeIntervalSinceNow / 60.0)))
        releaseDays = deltaMinutes / (24 * 60)
        let remAfterDays = deltaMinutes % (24 * 60)
        releaseHours = remAfterDays / 60
        releaseMinutes = remAfterDays % 60
    }

    @ViewBuilder
    private var aiProviderBanner: some View {
        let providers = appState.configuredAIProviders
        if providers.isEmpty {
            HStack(spacing: 8) {
                Text("✨ Thumbnail & Auto-AI")
                    .font(.subheadline.bold())
                Button {
                    appState.openPreferences(tab: .aiThumbnails)
                    openWindow(id: CamSlammWindowID.preferences)
                } label: {
                    Image(systemName: "gearshape")
                        .symbolRenderingMode(.monochrome)
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .help("Open AI & Thumbnails Preferences")

                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Need to add AI key in Preferences")
                    .font(.callout.weight(.medium))
                Spacer()
                Button("Open Preferences...") {
                    appState.openPreferences(tab: .aiThumbnails)
                    openWindow(id: CamSlammWindowID.preferences)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
            .padding(10)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        } else if providers.count == 1, let single = providers.first {
            HStack(spacing: 8) {
                Text("✨ Thumbnail & Auto-AI")
                    .font(.subheadline.bold())
                Button {
                    appState.openPreferences(tab: .aiThumbnails)
                    openWindow(id: CamSlammWindowID.preferences)
                } label: {
                    Image(systemName: "gearshape")
                        .symbolRenderingMode(.monochrome)
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .help("Open AI & Thumbnails Preferences")

                Divider().frame(height: 16)

                Text("Using AI Key: \(single.displayName)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        } else {
            let active = appState.effectiveAIProvider(for: itemProfile) ?? providers[0]
            HStack(spacing: 8) {
                Text("✨ Thumbnail & Auto-AI")
                    .font(.subheadline.bold())
                Button {
                    appState.openPreferences(tab: .aiThumbnails)
                    openWindow(id: CamSlammWindowID.preferences)
                } label: {
                    Image(systemName: "gearshape")
                        .symbolRenderingMode(.monochrome)
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .help("Open AI & Thumbnails Preferences")

                Divider().frame(height: 16)

                Picker("AI Key", selection: Binding(
                    get: { active },
                    set: { chosen in
                        appState.setPreferredAIProvider(chosen, forProfileID: itemProfile.id)
                    }
                )) {
                    ForEach(providers) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .frame(maxWidth: 260)
                Spacer()
            }
        }
    }

    private var currentDraftSnapshot: UploadQueueDraftSnapshot {
        let trimmedPrompt = thumbnailPromptDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return UploadQueueDraftSnapshot(
            title: YouTubeTitleValidator.clamp(title),
            description: descriptionText,
            tags: parsedTags(from: tagsText),
            privacyStatus: privacyStatus,
            scheduledPublishAt: privacyStatus == .scheduled ? scheduledPublishAt : nil,
            categoryID: categoryID,
            thumbnailPromptDescription: trimmedPrompt.isEmpty ? nil : thumbnailPromptDescription,
            thumbnailPromptImages: promptImages.isEmpty ? nil : Array(promptImages.prefix(ThumbnailPromptImageRef.maxAllowedCount)),
            selectedVideoTitlePresetID: selectedTitlePresetID,
            selectedThumbnailPresetID: selectedPresetID,
            selectedVideoDescriptionPresetID: selectedDescriptionPresetID,
            selectedVideoTagsPresetID: selectedTagsPresetID
        )
    }

    private func syncFieldsFromItem() {
        isSyncingFields = true
        title = YouTubeTitleValidator.clamp(item.title)
        descriptionText = item.description
        tagsText = item.tags.joined(separator: ", ")
        privacyStatus = item.privacyStatus
        let effectiveDate = max(Date().addingTimeInterval(60), item.scheduledPublishAt ?? Date().addingTimeInterval(3600))
        scheduledPublishAt = effectiveDate
        syncOffsetsFromScheduledDate(effectiveDate)
        categoryID = item.categoryID
        thumbnailPromptDescription = item.thumbnailPromptDescription ?? ""
        promptImages = item.thumbnailPromptImages ?? []
        selectedTitlePresetID = item.selectedVideoTitlePresetID
        selectedPresetID = item.selectedThumbnailPresetID
        selectedDescriptionPresetID = item.selectedVideoDescriptionPresetID
        selectedTagsPresetID = item.selectedVideoTagsPresetID
        hoveredPromptImageID = nil
        hoveredGeneratedVariationFilename = nil
        thumbnailSavedBanner = nil
        actionError = nil
        isSyncingFields = false
        hasUnsavedEdits = false
        loadThumbnailPreview()
        loadGeneratedVariationPreviews()
    }

    private func buildEditedItem() -> UploadQueueItem {
        var copy = item
        copy.title = YouTubeTitleValidator.clamp(title)
        copy.description = descriptionText
        copy.tags = parsedTags(from: tagsText)
        copy.privacyStatus = privacyStatus
        copy.scheduledPublishAt = privacyStatus == .scheduled ? max(Date().addingTimeInterval(60), scheduledPublishAt) : nil
        copy.categoryID = categoryID
        let trimmedPrompt = thumbnailPromptDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.thumbnailPromptDescription = trimmedPrompt.isEmpty ? nil : thumbnailPromptDescription
        copy.thumbnailPromptImages = promptImages.isEmpty ? nil : Array(promptImages.prefix(ThumbnailPromptImageRef.maxAllowedCount))
        copy.selectedVideoTitlePresetID = selectedTitlePresetID
        copy.selectedThumbnailPresetID = selectedPresetID
        copy.selectedVideoDescriptionPresetID = selectedDescriptionPresetID
        copy.selectedVideoTagsPresetID = selectedTagsPresetID
        return copy
    }

    private func saveSectionTextToFile(_ text: String, defaultFilename: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultFilename
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                actionError = nil
            } catch {
                actionError = "Failed to save text file: \(error.localizedDescription)"
            }
        }
    }

    private func loadSectionTextFromFile(maxChars: Int?, fieldName: String, onLoaded: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let raw = try String(contentsOf: url, encoding: .utf8)
                if let maxChars, raw.count > maxChars {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "\(fieldName) exceeds the \(maxChars)-character limit (\(raw.count) chars)."
                    alert.informativeText = "Truncate to the first \(maxChars) characters?"
                    alert.addButton(withTitle: "Truncate & Load")
                    alert.addButton(withTitle: "Cancel")
                    if alert.runModal() == .alertFirstButtonReturn {
                        onLoaded(String(raw.prefix(maxChars)))
                        actionError = nil
                    }
                } else {
                    onLoaded(raw)
                    actionError = nil
                }
            } catch {
                actionError = "Failed to load text file: \(error.localizedDescription)"
            }
        }
    }

    private func saveEdits() {
        let updated = buildEditedItem()
        Task {
            do {
                try await appState.uploadQueueManager.updateItem(updated)
                hasUnsavedEdits = false
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func revertEdits() {
        syncFieldsFromItem()
    }

    private func triggerUpload() {
        guard appState.requireProAccess() else {
            return
        }
        actionError = nil
        let updated = buildEditedItem()
        Task {
            do {
                try await appState.uploadQueueManager.updateItem(updated)
                hasUnsavedEdits = false
                appState.uploadQueueManager.startUpload(id: updated.id) { result in
                    if case .failure(let error) = result {
                        actionError = error.localizedDescription
                    }
                }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func runTranscribeAndDraft() {
        guard appState.requireProAccess() else {
            return
        }
        actionError = nil
        let profile = itemProfile
        Task {
            do {
                let updated = try await appState.runTranscribeAndOptionalAutoThumbnail(
                    itemID: item.id,
                    profile: profile
                )
                isSyncingFields = true
                title = YouTubeTitleValidator.clamp(updated.title)
                descriptionText = updated.description
                tagsText = updated.tags.joined(separator: ", ")
                isSyncingFields = false
                hasUnsavedEdits = (currentDraftSnapshot != updated.draftSnapshot)
                loadThumbnailPreview()
                loadGeneratedVariationPreviews()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func runAutoGenerateThumbnail() {
        guard appState.requireProAccess() else {
            return
        }
        actionError = nil
        thumbnailSavedBanner = nil
        let profile = itemProfile
        let count = thumbnailVariationCount
        Task {
            do {
                _ = try await appState.runGenerateAIThumbnail(
                    itemID: item.id,
                    profile: profile,
                    variationCount: count,
                    useAutoTranscriptPrompt: true
                )
                loadThumbnailPreview()
                loadGeneratedVariationPreviews()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func runGenerateThumbnail() {
        guard appState.requireProAccess() else {
            return
        }
        actionError = nil
        thumbnailSavedBanner = nil
        let profile = itemProfile
        let count = thumbnailVariationCount
        let trimmedPrompt = thumbnailPromptDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptOverride: String? = trimmedPrompt.isEmpty ? nil : thumbnailPromptDescription
        let imagesOverride: [ThumbnailPromptImageRef]? = promptImages.isEmpty
            ? nil
            : Array(promptImages.prefix(ThumbnailPromptImageRef.maxAllowedCount))
        Task {
            do {
                _ = try await appState.runGenerateAIThumbnail(
                    itemID: item.id,
                    profile: profile,
                    variationCount: count,
                    promptDescriptionOverride: promptOverride,
                    promptImagesOverride: imagesOverride,
                    useAutoTranscriptPrompt: false
                )
                loadThumbnailPreview()
                loadGeneratedVariationPreviews()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func deleteGeneratedVariation(_ filename: String) {
        Task {
            do {
                _ = try await appState.uploadQueueManager.deleteGeneratedThumbnailVariation(
                    filename: filename,
                    forItemID: item.id
                )
                if hoveredGeneratedVariationFilename == filename {
                    hoveredGeneratedVariationFilename = nil
                }
                loadThumbnailPreview()
                loadGeneratedVariationPreviews()
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func selectGeneratedVariation(_ filename: String) {
        let folderBookmark = itemProfile.outputFolderBookmark
        Task {
            do {
                let result = try await appState.uploadQueueManager.selectAndDownloadGeneratedThumbnail(
                    variationFilename: filename,
                    forItemID: item.id,
                    userTitleOverride: nil,
                    outputFolderBookmark: folderBookmark
                )
                resolvedThumbnailPath = result.savedURL.path
                thumbnailSavedBanner = "Saved to \(result.savedURL.path)"
                actionError = nil
                loadThumbnailPreview()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func chooseThumbnailFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .movie, .mpeg4Movie, .quickTimeMovie]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Image or Movie"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let contentType = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
        let movieExtensions: Set<String> = ["mov", "mp4", "m4v", "avi", "mkv"]
        let isMovie = (contentType?.conforms(to: .movie) == true)
            || (contentType?.conforms(to: .video) == true)
            || movieExtensions.contains(url.pathExtension.lowercased())

        if isMovie {
            let started = url.startAccessingSecurityScopedResource()
            moviePickerTarget = MovieFramePickerTarget(url: url, didStartSecurityScope: started)
        } else {
            let started = url.startAccessingSecurityScopedResource()
            defer {
                if started { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let rawData = try Data(contentsOf: url)
                guard !rawData.isEmpty,
                      let dims = ThumbnailImageProcessor.pixelDimensions(of: rawData) else {
                    actionError = "Could not read image dimensions for \"\(url.lastPathComponent)\"."
                    return
                }
                let bookmark = try? BookmarkHelper.createBookmark(for: url)
                let candidate = PendingThumbnailImageImport(
                    url: url,
                    bookmark: bookmark,
                    rawData: rawData,
                    width: dims.width,
                    height: dims.height
                )
                if !ThumbnailImageProcessor.isSixteenByNine(width: dims.width, height: dims.height) {
                    pendingAspectRatioThumbnail = candidate
                } else {
                    continueThumbnailImageImport(candidate)
                }
            } catch {
                actionError = "Could not read image file: \(error.localizedDescription)"
            }
        }
    }

    private func continueThumbnailImageImport(_ candidate: PendingThumbnailImageImport) {
        if candidate.width > ThumbnailPromptImageRef.maxPixelWidth
            || candidate.height > ThumbnailPromptImageRef.maxPixelHeight {
            pendingOversizedThumbnail = candidate
        } else {
            commitThumbnailImage(rawData: candidate.rawData, sourceFilePath: candidate.url.path)
        }
    }

    private func commitThumbnailImage(rawData: Data, sourceFilePath: String) {
        Task {
            do {
                _ = try await appState.uploadQueueManager.setThumbnailImageData(
                    rawData,
                    sourceFilePath: sourceFilePath,
                    forItemID: item.id
                )
                resolvedThumbnailPath = sourceFilePath
                loadThumbnailPreview()
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func startReducingThumbnailImage(_ candidate: PendingThumbnailImageImport) {
        reductionTask?.cancel()
        reductionCompletedCount = 0
        reductionTotalCount = 1
        reductionCurrentFilename = candidate.url.lastPathComponent
        isReducingPromptImages = true

        let itemSnapshot = item
        let folderBookmark = itemProfile.outputFolderBookmark

        reductionTask = Task { @MainActor in
            var writtenURL: URL?
            do {
                try Task.checkCancellation()
                let saved = try await appState.uploadQueueManager.saveReducedPromptImage(
                    sourceURL: candidate.url,
                    sourceBookmark: candidate.bookmark,
                    forItem: itemSnapshot,
                    outputFolderBookmark: folderBookmark
                )
                writtenURL = saved.savedURL
                try Task.checkCancellation()
                let reducedData = try Data(contentsOf: saved.savedURL)
                reductionCompletedCount = 1
                isReducingPromptImages = false
                reductionTask = nil
                commitThumbnailImage(rawData: reducedData, sourceFilePath: saved.savedURL.path)
            } catch is CancellationError {
                if let writtenURL {
                    try? FileManager.default.removeItem(at: writtenURL)
                }
                isReducingPromptImages = false
                reductionTask = nil
            } catch {
                if let writtenURL {
                    try? FileManager.default.removeItem(at: writtenURL)
                }
                isReducingPromptImages = false
                reductionTask = nil
                actionError = "Failed to reduce thumbnail image: \(error.localizedDescription)"
            }
        }
    }

    private func removeMainThumbnail() {
        Task {
            do {
                _ = try await appState.uploadQueueManager.removeThumbnail(forItemID: item.id)
                thumbnailNSImage = nil
                resolvedThumbnailPath = nil
                thumbnailSavedBanner = nil
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func loadThumbnailPreview() {
        guard let filename = item.localThumbnailFilename else {
            thumbnailNSImage = nil
            resolvedThumbnailPath = nil
            return
        }
        let explicitPath = item.localThumbnailFilePath
        Task {
            if let dir = try? await appState.store.thumbnailsDirectory() {
                let url = dir.appendingPathComponent(filename)
                thumbnailNSImage = NSImage(contentsOf: url)
                resolvedThumbnailPath = explicitPath ?? url.path
            }
        }
    }

    private func loadGeneratedVariationPreviews() {
        let filenames = item.generatedThumbnailFilenames ?? []
        guard !filenames.isEmpty else {
            generatedVariationImages = []
            return
        }
        let activeFilename = item.localThumbnailFilename
        let activeExplicitPath = item.localThumbnailFilePath
        Task {
            guard let dir = try? await appState.store.thumbnailsDirectory() else {
                generatedVariationImages = []
                return
            }
            var loaded: [(filename: String, filePath: String, image: NSImage)] = []
            for name in filenames {
                let url = dir.appendingPathComponent(name)
                if let img = NSImage(contentsOf: url) {
                    let displayPath: String
                    if activeFilename == name, let explicit = activeExplicitPath, !explicit.isEmpty {
                        displayPath = explicit
                    } else {
                        displayPath = url.path
                    }
                    loaded.append((filename: name, filePath: displayPath, image: img))
                }
            }
            generatedVariationImages = loaded
        }
    }

    private func revealInFinder() {
        var isStale = false
        if let url = try? URL(resolvingBookmarkData: item.videoFileBookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if let str = String(data: item.videoFileBookmark, encoding: .utf8), let url = URL(string: str) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func revealMainThumbnailInFinder() {
        if let explicitPath = item.localThumbnailFilePath,
           !explicitPath.isEmpty,
           FileManager.default.fileExists(atPath: explicitPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: explicitPath)])
            return
        }
        if let resolved = resolvedThumbnailPath,
           !resolved.isEmpty,
           FileManager.default.fileExists(atPath: resolved) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: resolved)])
            return
        }
        guard let filename = item.localThumbnailFilename else { return }
        Task {
            if let dir = try? await appState.store.thumbnailsDirectory() {
                let url = dir.appendingPathComponent(filename)
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }

    private func revealGeneratedVariationInFinder(_ variationFilename: String) {
        if item.localThumbnailFilename == variationFilename,
           let explicitPath = item.localThumbnailFilePath,
           !explicitPath.isEmpty,
           FileManager.default.fileExists(atPath: explicitPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: explicitPath)])
            return
        }
        Task {
            if let dir = try? await appState.store.thumbnailsDirectory() {
                let url = dir.appendingPathComponent(variationFilename)
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }
}

// MARK: - 6a. Prompt Image Card, Oversize Reduce Dialogs & Preset Dialogs

private struct OversizedPromptImagesSheet: View {
    let oversizedFilenames: [String]
    var secondaryButtonTitle: String = "Ignore"
    var detailText: String? = nil
    let onReduce: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.yellow)
                Text("Images Exceed 1280×1280 Limit")
                    .font(.headline)
            }

            Text("The following image\(oversizedFilenames.count == 1 ? " exceeds" : "s exceed") the maximum 1280×1280 dimensions:")
                .font(.callout)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(oversizedFilenames, id: \.self) { entry in
                        HStack(spacing: 6) {
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text(entry)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(maxHeight: 140)
            .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))

            Text(detailText ?? "Choose \"Reduce\" to proportionally scale \(oversizedFilenames.count == 1 ? "this image" : "these images") to fit inside 1280×1280 and save \"_reduced\" copies in the video's folder, or \"\(secondaryButtonTitle)\" to skip \(oversizedFilenames.count == 1 ? "it" : "them").")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Button(secondaryButtonTitle) {
                    onIgnore()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Reduce") {
                    onReduce()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 440)
    }
}

private struct ReducePromptImagesProgressSheet: View {
    let completedCount: Int
    let totalCount: Int
    let currentFilename: String
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Reducing Prompt Images...")
                .font(.headline)

            ProgressView(
                value: Double(min(completedCount, max(1, totalCount))),
                total: Double(max(1, totalCount))
            )
            .progressViewStyle(.linear)

            HStack {
                if !currentFilename.isEmpty {
                    Text("Processing \(min(completedCount + 1, max(1, totalCount))) of \(max(1, totalCount)): \(currentFilename)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("Preparing images...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 400)
        .interactiveDismissDisabled(true)
    }
}

private struct PromptImageCardView: View {
    let number: Int
    let imageRef: ThumbnailPromptImageRef
    let isHovered: Bool
    let onHoverChanged: (Bool) -> Void
    let onRemove: () -> Void
    let onRelinkMissing: () -> Void

    var body: some View {
        let loadedData = imageRef.loadImageData()
        let decodedImage = loadedData.flatMap { NSImage(data: $0) }
        let isMissing = (decodedImage == nil)

        ZStack {
            if let nsImage = decodedImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .frame(width: 120, height: 68)
                    .clipped()
            } else {
                Button {
                    onRelinkMissing()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title3)
                            .foregroundStyle(.yellow)
                        Text("Missing Image")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .frame(width: 120, height: 68)
                    .background(Color.orange.opacity(0.14))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 120, height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(isMissing ? Color.orange.opacity(0.75) : Color.secondary.opacity(0.35), lineWidth: 1)
        )
        // Lower-right corner 1..10 badge
        .overlay(alignment: .bottomTrailing) {
            Text("\(number)")
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
                .padding(4)
                .allowsHitTesting(false)
        }
        // Hover "×" button to remove image from the list
        .overlay(alignment: .topTrailing) {
            if isHovered {
                Button {
                    onRemove()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .bold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.black.opacity(0.78))
                }
                .buttonStyle(.plain)
                .padding(4)
                .help("Remove Image \(number)")
            }
        }
        .onHover { hovering in
            onHoverChanged(hovering)
        }
        .help(isMissing ? imageRef.oldFilename : imageRef.filePath)
        .contextMenu {
            Button("Reveal in Finder...") {
                if let url = imageRef.resolvedFileURL() {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            .disabled(isMissing)

            Divider()

            Button("Remove Image", role: .destructive) {
                onRemove()
            }
        }
    }
}

private struct SaveThumbnailPresetSheet: View {
    @Binding var presetName: String
    @Binding var errorMessage: String?
    let imageCount: Int
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Thumbnail Preset")
                .font(.headline)

            Text("Saves the current Thumbnail Description and \(imageCount) prompt image file path\(imageCount == 1 ? "" : "s") (max 1280×1280). Preset names must be unique.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Unique Preset Name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    onSave()
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Save Preset") {
                    onSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}

private struct DeleteThumbnailPresetSheet: View {
    let presets: [ThumbnailPromptPreset]
    @Binding var selectedID: UUID?
    let onDelete: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Delete Thumbnail Preset")
                .font(.headline)

            Picker("Preset", selection: $selectedID) {
                ForEach(presets) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Delete Preset", role: .destructive) {
                    if let id = selectedID {
                        onDelete(id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedID == nil)
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}

// MARK: - 6a-2. Video Content Description Live YouTube Highlighter & Preset Dialogs

private struct YouTubeHighlightedTextEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text

        scrollView.documentView = textView
        Coordinator.applyHighlights(to: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            context.coordinator.isProgrammaticUpdate = true
            textView.string = text
            Coordinator.applyHighlights(to: textView)
            context.coordinator.isProgrammaticUpdate = false
        } else if !textView.hasMarkedText() {
            Coordinator.applyHighlights(to: textView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var isProgrammaticUpdate: Bool = false

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate,
                  let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
            Self.applyHighlights(to: textView)
        }

        static func applyHighlights(to textView: NSTextView) {
            guard !textView.hasMarkedText(),
                  let storage = textView.textStorage else { return }

            let currentString = textView.string
            let nsLength = (currentString as NSString).length
            let fullRange = NSRange(location: 0, length: nsLength)
            let baseFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let baseAttributes: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: NSColor.labelColor,
                .backgroundColor: NSColor.clear
            ]
            let illegalAttributes: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: NSColor.black,
                .backgroundColor: NSColor.systemYellow
            ]

            let savedRanges = textView.selectedRanges
            storage.beginEditing()
            if nsLength > 0 {
                storage.setAttributes(baseAttributes, range: fullRange)
                let validation = YouTubeDescriptionValidator.validate(currentString)
                for range in validation.illegalRanges where range.location >= 0 && NSMaxRange(range) <= nsLength {
                    storage.addAttributes(illegalAttributes, range: range)
                }
            }
            storage.endEditing()
            textView.typingAttributes = baseAttributes
            textView.selectedRanges = savedRanges
        }
    }
}

private struct SaveVideoDescriptionPresetSheet: View {
    @Binding var presetName: String
    @Binding var errorMessage: String?
    let profileName: String
    let illegalTextWarning: String?
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Video Content Description Preset")
                .font(.headline)

            Text("Saves the current Video Content Description text to profile \"\(profileName)\". Preset names must be unique.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let illegalTextWarning {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .font(.callout)
                    Text("Warning: This description contains illegal YouTube text. \(illegalTextWarning)")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.yellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.yellow.opacity(0.65), lineWidth: 1)
                )
            }

            TextField("Unique Preset Name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    onSave()
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(illegalTextWarning == nil ? "Save Preset" : "Save Preset Anyway") {
                    onSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}

private struct DeleteVideoDescriptionPresetSheet: View {
    let presets: [VideoDescriptionPreset]
    @Binding var selectedID: UUID?
    let onDelete: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Delete Video Content Description Preset")
                .font(.headline)

            Picker("Preset", selection: $selectedID) {
                ForEach(presets) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Delete Preset", role: .destructive) {
                    if let id = selectedID {
                        onDelete(id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedID == nil)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}

private struct SaveVideoTagsPresetSheet: View {
    @Binding var presetName: String
    @Binding var errorMessage: String?
    let profileName: String
    let tagCount: Int
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Video Tags Preset")
                .font(.headline)

            Text("Saves \(tagCount) tag\(tagCount == 1 ? "" : "s") to profile \"\(profileName)\". Preset names must be unique.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Unique Preset Name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    onSave()
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Save Preset") {
                    onSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}

private struct DeleteVideoTagsPresetSheet: View {
    let presets: [VideoTagsPreset]
    @Binding var selectedID: UUID?
    let onDelete: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Delete Video Tags Preset")
                .font(.headline)

            Picker("Preset", selection: $selectedID) {
                ForEach(presets) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Delete Preset", role: .destructive) {
                    if let id = selectedID {
                        onDelete(id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedID == nil)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}

private struct SaveVideoTitlePresetSheet: View {
    @Binding var presetName: String
    @Binding var errorMessage: String?
    let profileName: String
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Video Title Preset")
                .font(.headline)

            Text("Saves the current Video Title text to profile \"\(profileName)\". Preset names must be unique.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Unique Preset Name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    onSave()
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Save Preset") {
                    onSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}

private struct DeleteVideoTitlePresetSheet: View {
    let presets: [VideoTitlePreset]
    @Binding var selectedID: UUID?
    let onDelete: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Delete Video Title Preset")
                .font(.headline)

            Picker("Preset", selection: $selectedID) {
                ForEach(presets) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Delete Preset", role: .destructive) {
                    if let id = selectedID {
                        onDelete(id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedID == nil)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}

private struct RenameQueuePresetSheet: View {
    let sectionTitle: String
    let profileName: String
    @Binding var presetName: String
    @Binding var errorMessage: String?
    let onRename: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename \(sectionTitle) Preset")
                .font(.headline)

            Text("Enter a unique preset name for \(sectionTitle) in profile \"\(profileName)\".")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Unique Preset Name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    onRename()
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Rename") {
                    onRename()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}

// MARK: - 6b. Movie Thumbnail Frame Picker Dialog (`HH:MM:SS:ff` + Scrub Slider)

private struct FrameTimecodeTextField: NSViewRepresentable {
    @Binding var text: String
    var onCommit: () -> Void
    var onArrowStep: (_ up: Bool, _ shiftHeld: Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        field.alignment = .center
        field.bezelStyle = .roundedBezel
        field.isBordered = true
        field.isEditable = true
        field.lineBreakMode = .byClipping
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.currentEditor() == nil && nsView.stringValue != text {
            nsView.stringValue = text
        } else if let editor = nsView.currentEditor(), editor.string != text && context.coordinator.didJustStepWithArrow {
            nsView.stringValue = text
            editor.string = text
            context.coordinator.didJustStepWithArrow = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FrameTimecodeTextField
        var didJustStepWithArrow: Bool = false

        init(parent: FrameTimecodeTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onCommit()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            let event = NSApp.currentEvent
            let shiftHeld = event?.modifierFlags.contains(.shift) ?? false

            if let keyCode = event?.keyCode, event?.type == .keyDown {
                if keyCode == 126 { // Up Arrow
                    didJustStepWithArrow = true
                    parent.onArrowStep(true, shiftHeld)
                    return true
                }
                if keyCode == 125 { // Down Arrow
                    didJustStepWithArrow = true
                    parent.onArrowStep(false, shiftHeld)
                    return true
                }
            }

            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                didJustStepWithArrow = true
                parent.onArrowStep(true, false)
                return true
            case #selector(NSResponder.moveUpAndModifySelection(_:)):
                didJustStepWithArrow = true
                parent.onArrowStep(true, true)
                return true
            case #selector(NSResponder.moveDown(_:)):
                didJustStepWithArrow = true
                parent.onArrowStep(false, false)
                return true
            case #selector(NSResponder.moveDownAndModifySelection(_:)):
                didJustStepWithArrow = true
                parent.onArrowStep(false, true)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onCommit()
                return true
            default:
                return false
            }
        }
    }
}

@MainActor
private final class FrameStepKeyMonitor {
    private var token: Any?
    private var onStep: (@MainActor (_ up: Bool, _ shiftHeld: Bool) -> Void)?

    func start(onStep: @escaping @MainActor (_ up: Bool, _ shiftHeld: Bool) -> Void) {
        stop()
        self.onStep = onStep
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 126 || event.keyCode == 125 else {
                return event
            }
            let isUp = (event.keyCode == 126)
            let shiftHeld = event.modifierFlags.contains(.shift)
            let handled: Bool = MainActor.assumeIsolated {
                guard let self else { return false }
                if let responder = NSApp.keyWindow?.firstResponder,
                   (responder is NSText || responder is NSTextView || responder is NSTextField) {
                    return false
                }
                self.onStep?(isUp, shiftHeld)
                return true
            }
            return handled ? nil : event
        }
    }

    func stop() {
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
        }
        onStep = nil
    }
}

private struct MovieThumbnailFramePickerSheet: View {
    let movieURL: URL
    let didStartSecurityScope: Bool
    let onPickImageData: @MainActor (Data) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var fps: Int = 30
    @State private var maxFrames: Int = 1
    @State private var currentFrame: Int = 0
    @State private var timecodeText: String = "00:00:00:00"
    @State private var previewImage: NSImage?
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?
    @State private var frameDecodeTask: Task<Void, Never>?
    @State private var keyMonitor = FrameStepKeyMonitor()

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Pick Thumbnail Frame")
                    .font(.headline)
                Spacer()
                Text(movieURL.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            ZStack {
                Color.black
                if let previewImage {
                    Image(nsImage: previewImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    ProgressView("Loading frame...")
                        .colorScheme(.dark)
                }
            }
            .frame(width: 512, height: 288)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
            )

            // Scrub Slider
            Slider(
                value: Binding(
                    get: { Double(currentFrame) },
                    set: { newVal in
                        seekToFrame(Int(newVal.rounded()))
                    }
                ),
                in: 0...Double(max(1, maxFrames))
            )

            // HH:MM:SS:ff Timecode Entry + Arrow Stepper Controls
            HStack(spacing: 10) {
                Text("Timecode (HH:MM:SS:ff):")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                FrameTimecodeTextField(
                    text: $timecodeText,
                    onCommit: {
                        commitTypedTimecode()
                    },
                    onArrowStep: { up, shiftHeld in
                        stepByArrow(up: up, shiftHeld: shiftHeld)
                    }
                )
                .frame(width: 126, height: 24)

                VStack(spacing: 1) {
                    Button {
                        let shift = NSEvent.modifierFlags.contains(.shift)
                        stepByArrow(up: true, shiftHeld: shift)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.borderless)

                    Button {
                        let shift = NSEvent.modifierFlags.contains(.shift)
                        stepByArrow(up: false, shiftHeld: shift)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.borderless)
                }

                Text("↑/↓ ±1 frame, ⇧↑/↓ ±10 frames (\(fps) fps • Total \(VideoFrameTimecodeFormatter.format(totalFrames: maxFrames, fps: fps)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Use This Frame") {
                    confirmSelection()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving)
            }
        }
        .padding(18)
        .frame(width: 560)
        .task {
            await loadMovieMetadata()
        }
        .onAppear {
            keyMonitor.start { up, shiftHeld in
                stepByArrow(up: up, shiftHeld: shiftHeld)
            }
        }
        .onDisappear {
            frameDecodeTask?.cancel()
            keyMonitor.stop()
            if didStartSecurityScope {
                movieURL.stopAccessingSecurityScopedResource()
            }
        }
    }

    private func stepByArrow(up: Bool, shiftHeld: Bool) {
        let baseFrame = VideoFrameTimecodeFormatter.parse(timecodeText, fps: fps) ?? currentFrame
        let stepped = VideoFrameTimecodeFormatter.stepFrames(
            currentFrame: baseFrame,
            up: up,
            shiftHeld: shiftHeld,
            maxFrames: maxFrames
        )
        seekToFrame(stepped)
    }

    private func commitTypedTimecode() {
        if let parsed = VideoFrameTimecodeFormatter.parse(timecodeText, fps: fps) {
            let clamped = max(0, min(maxFrames, parsed))
            seekToFrame(clamped)
        } else {
            timecodeText = VideoFrameTimecodeFormatter.format(totalFrames: currentFrame, fps: fps)
        }
    }

    private func seekToFrame(_ targetFrame: Int) {
        let clamped = max(0, min(maxFrames, targetFrame))
        currentFrame = clamped
        timecodeText = VideoFrameTimecodeFormatter.format(totalFrames: clamped, fps: fps)
        requestFramePreview(frame: clamped)
    }

    private func loadMovieMetadata() async {
        do {
            let info = try await Self.loadMovieTimingInfo(from: movieURL)
            fps = info.fps
            maxFrames = info.maxFrames
            seekToFrame(0)
        } catch {
            errorMessage = "Could not inspect movie: \(error.localizedDescription)"
        }
    }

    private func requestFramePreview(frame: Int) {
        let url = movieURL
        let activeFPS = fps
        frameDecodeTask?.cancel()
        frameDecodeTask = Task {
            do {
                let cgImage = try await Self.extractCGImage(from: url, frame: frame, fps: activeFPS)
                guard !Task.isCancelled else { return }
                previewImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = "Could not decode frame: \(error.localizedDescription)"
            }
        }
    }

    private func confirmSelection() {
        isSaving = true
        let url = movieURL
        let frame = currentFrame
        let activeFPS = fps
        Task {
            defer { isSaving = false }
            do {
                let cgImage = try await Self.extractCGImage(from: url, frame: frame, fps: activeFPS)
                let pngData = try Self.encodePNGData(from: cgImage)
                onPickImageData(pngData)
                dismiss()
            } catch {
                errorMessage = "Could not extract selected frame: \(error.localizedDescription)"
            }
        }
    }

    private nonisolated static func loadMovieTimingInfo(from url: URL) async throws -> (fps: Int, maxFrames: Int) {
        let asset = AVURLAsset(url: url)
        let durationTime = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        var detectedFPS = 30
        if let videoTrack = tracks.first,
           let nominal = try? await videoTrack.load(.nominalFrameRate),
           nominal.isFinite && nominal > 0 {
            detectedFPS = VideoFrameTimecodeFormatter.sanitizedFPS(Int(nominal.rounded()))
        }
        let seconds = max(0, CMTimeGetSeconds(durationTime))
        let total = max(0, VideoFrameTimecodeFormatter.totalFrames(for: seconds, fps: detectedFPS) - 1)
        return (detectedFPS, total)
    }

    private nonisolated static func extractCGImage(from url: URL, frame: Int, fps: Int) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let safeFPS = VideoFrameTimecodeFormatter.sanitizedFPS(fps)
        let time = CMTime(value: CMTimeValue(max(0, frame)), timescale: CMTimeScale(safeFPS))

        let exactGen = AVAssetImageGenerator(asset: asset)
        exactGen.appliesPreferredTrackTransform = true
        exactGen.requestedTimeToleranceBefore = .zero
        exactGen.requestedTimeToleranceAfter = .zero
        exactGen.maximumSize = CGSize(width: 1920, height: 1080)

        if let (cg, _) = try? await exactGen.image(at: time) {
            return cg
        }

        let fallbackGen = AVAssetImageGenerator(asset: asset)
        fallbackGen.appliesPreferredTrackTransform = true
        fallbackGen.maximumSize = CGSize(width: 1920, height: 1080)
        let (cg, _) = try await fallbackGen.image(at: time)
        return cg
    }

    private nonisolated static func encodePNGData(from cgImage: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw AIServiceError.imageEncodingFailed
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw AIServiceError.imageEncodingFailed
        }
        return data as Data
    }
}

// MARK: - 7. Preferences Window

/// Ensures the hosting `NSWindow` displays `"Preferences"` in a visible standard title bar and
/// migrates any previously cached narrow frame to >= 700px wide once so all 5 tabs appear expanded on open.
private struct PreferencesWindowConfigurator: NSViewRepresentable {
    private static let widthMigratedKey = "com.camslamm.preferencesWidthMigratedV19"

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        Task { @MainActor [weak view] in
            guard let window = view?.window else { return }
            Self.configure(window, clearInitialFocus: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor [weak nsView] in
            guard let window = nsView?.window else { return }
            Self.configure(window, clearInitialFocus: false)
        }
    }

    @MainActor
    private static func configure(_ window: NSWindow, clearInitialFocus: Bool) {
        if window.title != "Preferences" {
            window.title = "Preferences"
        }
        if window.titleVisibility != .visible {
            window.titleVisibility = .visible
        }
        if clearInitialFocus {
            DispatchQueue.main.async {
                window.makeFirstResponder(nil)
            }
        }
        window.titlebarAppearsTransparent = false

        if !UserDefaults.standard.bool(forKey: widthMigratedKey) {
            UserDefaults.standard.set(true, forKey: widthMigratedKey)
            if window.frame.width < 660 {
                var frame = window.frame
                frame.size.width = 700
                frame.size.height = max(frame.size.height, 500)
                window.setFrame(frame, display: true, animate: false)
            }
        }
    }
}

public struct PreferencesWindowView: View {
    public static let collapsedTabThresholdWidth: CGFloat = 585

    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var geminiKey: String = ""
    @State private var editingPromptProvider: AIImageProvider? = nil
    @State private var openAIKey: String = ""
    @State private var keyStatus: String?
    @State private var oauthStatus: String?
    @State private var containerWidth: CGFloat = 700

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(spacing: 0) {
            preferencesTabBar
            Divider()

            Group {
                switch appState.selectedPreferencesTab {
                case .profiles:
                    profilesTab
                case .recording:
                    profileOutputTab
                case .youtube:
                    youTubeOAuthTab
                case .aiThumbnails:
                    aiThumbnailTab
                case .subscription:
                    PaywallView(subscriptionManager: appState.subscriptionManager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 380, idealWidth: 700, minHeight: 460)
        .navigationTitle("Preferences")
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        containerWidth = proxy.size.width
                    }
                    .onChange(of: proxy.size.width) { _, newWidth in
                        containerWidth = newWidth
                    }
            }
        )
        .background(PreferencesWindowConfigurator().frame(width: 0, height: 0))
        .onAppear {
            geminiKey = (try? KeychainStore.loadAPIKey(for: .gemini)) ?? ""
            openAIKey = (try? KeychainStore.loadAPIKey(for: .openAI)) ?? ""
        }
    }

    @ViewBuilder
    private var preferencesTabBar: some View {
        if containerWidth >= Self.collapsedTabThresholdWidth {
            HStack(spacing: 4) {
                ForEach(PreferencesTab.allCases) { tab in
                    let isSelected = appState.selectedPreferencesTab == tab
                    Button {
                        appState.selectedPreferencesTab = tab
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.systemImage)
                                .font(.callout)
                            Text(tab.title)
                                .font(.callout.weight(isSelected ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.bar)
        } else {
            HStack(spacing: 8) {
                Menu {
                    ForEach(PreferencesTab.allCases) { tab in
                        Button {
                            appState.selectedPreferencesTab = tab
                        } label: {
                            Label(tab.title, systemImage: tab.systemImage)
                                .labelStyle(.titleAndIcon)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: appState.selectedPreferencesTab.systemImage)
                        Text(appState.selectedPreferencesTab.title)
                            .fontWeight(.medium)
                    }
                }
                .labelStyle(.titleAndIcon)
                .menuStyle(.borderedButton)
                .frame(maxWidth: 240)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }

    private var profilesTab: some View {
        VStack(spacing: 0) {
            List {
                ForEach(appState.profiles) { profile in
                    let isActive = profile.id == appState.activeProfileID
                    let hasTokens = appState.oauthManager.hasCredentials(forProfileID: profile.id)
                    HStack(spacing: 10) {
                        Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isActive ? Color.accentColor : .secondary)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name)
                                .fontWeight(isActive ? .semibold : .regular)
                            let folderPath = profile.outputFolderBookmark == nil
                                ? "Not Selected"
                                : (AppState.outputFolderPath(for: profile.outputFolderBookmark) ?? "Configured")
                            HStack(spacing: 4) {
                                if let yt = profile.youtubeChannel {
                                    Image(systemName: hasTokens ? "play.rectangle.fill" : "exclamationmark.triangle")
                                        .foregroundStyle(hasTokens ? Color.red : Color.orange)
                                    Text(hasTokens ? yt.channelTitle : "\(yt.channelTitle) (Reconnect)")
                                        .foregroundStyle(hasTokens ? Color.primary : Color.orange)
                                } else {
                                    Image(systemName: "play.rectangle")
                                        .foregroundStyle(.secondary)
                                    Text("No YouTube")
                                        .foregroundStyle(.secondary)
                                }
                                Text("•")
                                    .foregroundStyle(.secondary)
                                Text("\(profile.scenes.count) scene\(profile.scenes.count == 1 ? "" : "s")")
                                    .foregroundStyle(.secondary)
                                Text("•")
                                    .foregroundStyle(.secondary)
                                Text(profile.resolution.rawValue)
                                    .foregroundStyle(.secondary)
                                Text("•")
                                    .foregroundStyle(.secondary)
                                Text(folderPath)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(folderPath)
                            }
                            .font(.caption)
                        }

                        Spacer()

                        if !isActive {
                            Button("Switch") {
                                appState.selectProfile(id: profile.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Button {
                            appState.inspectedProfileID = profile.id
                            openWindow(id: CamSlammWindowID.profileInfo)
                        } label: {
                            Image(systemName: "info.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Open Profile Information")

                        Button {
                            _ = appState.duplicateProfile(id: profile.id)
                        } label: {
                            Image(systemName: "plus.square.on.square")
                        }
                        .buttonStyle(.borderless)
                        .help("Duplicate Profile")

                        Button(role: .destructive) {
                            appState.deleteProfile(id: profile.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(appState.profiles.count <= 1)
                        .help("Delete Profile")
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        appState.inspectedProfileID = profile.id
                        openWindow(id: CamSlammWindowID.profileInfo)
                    }
                    .onTapGesture(count: 1) {
                        appState.selectProfile(id: profile.id)
                    }
                }
            }

            Divider()

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text("Double-click a profile to edit its settings and YouTube credentials.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button("New Profile...") {
                        let created = appState.createProfile(name: "Profile \(appState.profiles.count + 1)")
                        appState.inspectedProfileID = created.id
                        openWindow(id: CamSlammWindowID.profileInfo)
                    }
                    .buttonStyle(.borderedProminent)

                    Spacer()

                    Button("Save Profile to File...") {
                        appState.exportActiveProfileToFile()
                    }
                    Button("Open Profile File...") {
                        appState.importProfileFromFile()
                    }
                }
            }
            .padding(12)
        }
    }

    private var profileOutputTab: some View {
        Form {
            TextField("Profile Name", text: Binding(
                get: { appState.activeProfile.name },
                set: { val in
                    var p = appState.activeProfile
                    p.name = val
                    appState.activeProfile = p
                }
            ))

            Picker("Resolution", selection: Binding(
                get: { appState.activeProfile.resolution },
                set: { val in
                    var p = appState.activeProfile
                    p.resolution = val
                    appState.activeProfile = p
                }
            )) {
                Text("1080p 30fps").tag(VideoResolution.fhd1080p30)
                Text("1080p 60fps").tag(VideoResolution.fhd1080p60)
                Text("4K 30fps").tag(VideoResolution.uhd4K30)
                Text("YouTube Short - 1080 × 1920 9:16 Vertical (30fps)").tag(VideoResolution.youtubeShort1080x1920p30)
                Text("YouTube Short - 1080 × 1920 9:16 Vertical (60fps)").tag(VideoResolution.youtubeShort1080x1920p60)
            }

            Picker("Codec", selection: Binding(
                get: { appState.activeProfile.codec },
                set: { val in
                    var p = appState.activeProfile
                    p.codec = val
                    appState.activeProfile = p
                }
            )) {
                Text("H.264 (Max Compatibility)").tag(VideoCodec.h264)
                Text("HEVC (Smaller Files)").tag(VideoCodec.hevc)
            }

            Picker("Container", selection: Binding(
                get: { appState.activeProfile.container },
                set: { val in
                    var p = appState.activeProfile
                    p.container = val
                    appState.activeProfile = p
                }
            )) {
                Text("Fragmented .mov (Crash-Safe Default)").tag(RecordingContainer.movFragmented)
                Text(".mp4").tag(RecordingContainer.mp4)
            }

            Toggle("Auto-Transcribe & Draft Metadata After Recording", isOn: Binding(
                get: { appState.activeProfile.autoTranscribeAfterRecording },
                set: { val in
                    var p = appState.activeProfile
                    p.autoTranscribeAfterRecording = val
                    appState.activeProfile = p
                }
            ))

            HStack {
                Text("Output Folder")
                Spacer()
                Text(appState.activeProfile.outputFolderBookmark == nil ? "Not Selected" : (AppState.outputFolderPath(for: appState.activeProfile.outputFolderBookmark) ?? "Configured"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(AppState.outputFolderPath(for: appState.activeProfile.outputFolderBookmark) ?? "")
                    .foregroundStyle(.secondary)
                Button("Choose...") {
                    _ = appState.chooseOutputFolder()
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var youTubeOAuthTab: some View {
        let profile = appState.activeProfile
        let hasTokens = appState.oauthManager.hasCredentials(forProfileID: profile.id)
        return Form {
            Section("Profile: \(profile.name)") {
                if let channel = profile.youtubeChannel {
                    LabeledContent("Connected Channel", value: channel.channelTitle)
                    LabeledContent("Channel ID", value: channel.channelID)
                    LabeledContent("Credentials") {
                        Text(hasTokens ? "Authorized in Keychain" : "Sign-in required on this Mac")
                            .foregroundStyle(hasTokens ? .green : .orange)
                    }
                    HStack {
                        if !hasTokens {
                            Button("Sign In / Reconnect YouTube Channel") {
                                connectYouTube()
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button("Switch YouTube Account...") {
                                connectYouTube()
                            }
                        }
                        Button("Disconnect YouTube Channel", role: .destructive) {
                            try? appState.oauthManager.disconnectProfile(profileID: profile.id)
                            var p = appState.activeProfile
                            p.youtubeChannel = nil
                            appState.activeProfile = p
                        }
                    }
                } else {
                    Text("No YouTube channel connected to \"\(profile.name)\". Each profile stores its own isolated OAuth credentials in Keychain.")
                        .foregroundStyle(.secondary)
                    Button("Connect YouTube Channel (OAuth + PKCE)") {
                        connectYouTube()
                    }
                    .buttonStyle(.borderedProminent)
                }

                if let oauthStatus {
                    Text(oauthStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var aiThumbnailTab: some View {
        Form {
            Section("Bring Your Own API Key (Stored in macOS Keychain)") {
                HStack(spacing: 8) {
                    SecureField("Gemini API Key", text: $geminiKey, prompt: Text("Enter API Key Here"))
                    Button("Remove Key", role: .destructive) {
                        geminiKey = ""
                        do {
                            try appState.apiKeyStorage.deleteAPIKey(for: .gemini)
                            appState.refreshConfiguredAIProviders()
                            keyStatus = "Removed Gemini API key from Keychain."
                        } catch {
                            keyStatus = "Keychain error: \(error.localizedDescription)"
                        }
                    }
                    .controlSize(.small)

                    Link(destination: AIImageProvider.gemini.getAPIKeyURL) {
                        Label("Get Key", systemImage: "arrow.up.right.square")
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help(AIImageProvider.gemini.getAPIKeyURL.absoluteString)

                    Button {
                        editingPromptProvider = .gemini
                    } label: {
                        Image(systemName: "gearshape")
                            .symbolRenderingMode(.monochrome)
                            .font(.body)
                    }
                    .buttonStyle(.borderless)
                    .help("Edit Auto-Generate Prompt for Gemini")
                }

                HStack(spacing: 8) {
                    SecureField("OpenAI (ChatGPT) API Key", text: $openAIKey, prompt: Text("Enter API Key Here"))
                    Button("Remove Key", role: .destructive) {
                        openAIKey = ""
                        do {
                            try appState.apiKeyStorage.deleteAPIKey(for: .openAI)
                            appState.refreshConfiguredAIProviders()
                            keyStatus = "Removed OpenAI (ChatGPT) API key from Keychain."
                        } catch {
                            keyStatus = "Keychain error: \(error.localizedDescription)"
                        }
                    }
                    .controlSize(.small)

                    Link(destination: AIImageProvider.openAI.getAPIKeyURL) {
                        Label("Get Key", systemImage: "arrow.up.right.square")
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help(AIImageProvider.openAI.getAPIKeyURL.absoluteString)

                    Button {
                        editingPromptProvider = .openAI
                    } label: {
                        Image(systemName: "gearshape")
                            .symbolRenderingMode(.monochrome)
                            .font(.body)
                    }
                    .buttonStyle(.borderless)
                    .help("Edit Auto-Generate Prompt for OpenAI")
                }

                HStack {
                    Button("Save API Keys to Keychain") {
                        do {
                            let trimmedGemini = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            let trimmedOpenAI = openAIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmedGemini.isEmpty {
                                try appState.apiKeyStorage.deleteAPIKey(for: .gemini)
                            } else {
                                try appState.apiKeyStorage.saveAPIKey(trimmedGemini, for: .gemini)
                            }
                            if trimmedOpenAI.isEmpty {
                                try appState.apiKeyStorage.deleteAPIKey(for: .openAI)
                            } else {
                                try appState.apiKeyStorage.saveAPIKey(trimmedOpenAI, for: .openAI)
                            }
                            appState.refreshConfiguredAIProviders()
                            keyStatus = "API keys updated in Keychain."
                        } catch {
                            keyStatus = "Keychain error: \(error.localizedDescription)"
                        }
                    }
                    if let keyStatus {
                        Text(keyStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $editingPromptProvider) { provider in
            let profile = appState.activeProfile
            AutoThumbnailPromptEditorSheet(
                provider: provider,
                profileName: profile.name,
                initialPrompt: appState.effectiveAutoThumbnailPrompt(for: provider, profile: profile, item: nil),
                allowThisVideoOnly: false,
                onApplyThisVideoOnly: nil,
                onApplyProfileFuture: { newPrompt in
                    appState.setProfileAutoThumbnailPrompt(newPrompt, for: provider, profileID: profile.id)
                },
                onApplyGlobalFuture: { newPrompt in
                    appState.setGlobalAutoThumbnailPrompt(newPrompt, for: provider)
                }
            )
        }
    }

    private func connectYouTube() {
        let profileID = appState.activeProfile.id
        oauthStatus = "Opening Google sign-in..."
        Task {
            do {
                let auth = try await appState.oauthManager.authorizeProfile(profileID: profileID)
                if let conflict = GoogleOAuthManager.conflictingProfileName(
                    forChannelID: auth.channelID,
                    excludingProfileID: profileID,
                    in: appState.profiles
                ) {
                    oauthStatus = "Connected \(auth.channelTitle) (Note: also linked to profile \"\(conflict)\")."
                } else {
                    oauthStatus = "Connected \(auth.channelTitle)."
                }
                var p = appState.activeProfile
                p.youtubeChannel = YouTubeChannelConfig(
                    channelID: auth.channelID,
                    channelTitle: auth.channelTitle
                )
                appState.activeProfile = p
            } catch {
                oauthStatus = "Sign-in failed: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 8. StoreKit 2 Paywall & Subscription Management View

public struct PaywallView: View {
    @Bindable var subscriptionManager: SubscriptionManager

    public init(subscriptionManager: SubscriptionManager) {
        self.subscriptionManager = subscriptionManager
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "video.badge.waveform.fill")
                    .font(.system(size: 42))
                    .foregroundStyle(Color.accentColor)

                Text("CamSlamm Pro")
                    .font(.title.bold())

                Text("Multi-camera recording, GPU overlays, on-device transcription, BYOK AI thumbnails, and YouTube uploads — 100% local on your Mac.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 440)

                subscriptionStateSection

                if let msg = subscriptionManager.statusMessage {
                    Text(msg)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 440)
                }

                HStack(spacing: 18) {
                    Button("Restore Purchases") {
                        Task { await subscriptionManager.restorePurchases() }
                    }
                    .buttonStyle(.link)

                    Link("Privacy Policy", destination: SubscriptionManager.privacyPolicyURL)
                    Link("Terms of Use", destination: SubscriptionManager.termsOfUseURL)
                }
                .font(.caption)
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 340, minHeight: 340)
    }

    @ViewBuilder
    private var subscriptionStateSection: some View {
        if subscriptionManager.isCancelledWithRemainingTime {
            let days = subscriptionManager.subscriptionDaysRemaining
            let unit = days == 1 ? "day" : "days"
            VStack(spacing: 10) {
                Label("Subscription Cancelled", systemImage: "clock.badge.exclamationmark")
                    .font(.headline)
                    .foregroundStyle(.orange)

                if days > 0 {
                    Text("\(days) \(unit) remaining on subscription")
                        .font(.subheadline.weight(.semibold))
                }

                if let exp = subscriptionManager.storeKitExpirationDate {
                    Text("Pro access continues until \(SubscriptionManager.formatExpirationDate(exp)). You can renew your subscription at any time.")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 420)
                }

                Button {
                    Task { await subscriptionManager.renewSubscription() }
                } label: {
                    let price = subscriptionManager.monthlyProduct?.displayPrice ?? "$7.99"
                    Text("Renew Subscription (\(price)/month)")
                        .fontWeight(.semibold)
                        .frame(maxWidth: 280)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(subscriptionManager.isLoading)

                HStack(spacing: 14) {
                    Button("Manage in App Store...") {
                        subscriptionManager.openManageSubscriptions()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Refresh Status") {
                        Task { await subscriptionManager.refreshEntitlements() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(14)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        } else if subscriptionManager.isSubscribed {
            VStack(spacing: 10) {
                if subscriptionManager.isStoreKitIntroTrial {
                    let days = subscriptionManager.activeTrialDaysRemaining
                    let unit = days == 1 ? "day" : "days"
                    Label("Free Trial Active — \(days) \(unit) remaining", systemImage: "checkmark.seal.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                } else {
                    Label("Subscription Active", systemImage: "checkmark.seal.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                }

                if let exp = subscriptionManager.storeKitExpirationDate {
                    Text("Auto-renews on \(SubscriptionManager.formatExpirationDate(exp)) unless cancelled.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    Button("Cancel Subscription...") {
                        subscriptionManager.openManageSubscriptions()
                    }
                    .buttonStyle(.bordered)

                    Button("Refresh Status") {
                        Task { await subscriptionManager.refreshEntitlements() }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(14)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        } else {
            let expFormatted = SubscriptionManager.formatExpirationDate(subscriptionManager.localTrialExpirationDate)
            VStack(spacing: 12) {
                if subscriptionManager.isLocalTrialActive {
                    let days = subscriptionManager.localTrialDaysRemaining
                    let unit = days == 1 ? "day" : "days"
                    Label("\(days) \(unit) left on free trial, Expires \(expFormatted)", systemImage: "hourglass")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                } else {
                    Label("Free trial ended on \(expFormatted)", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                }

                Button {
                    Task { await subscriptionManager.purchase() }
                } label: {
                    let price = subscriptionManager.monthlyProduct?.displayPrice ?? "$7.99"
                    Text("Purchase Subscription — \(price)/month")
                        .fontWeight(.semibold)
                        .frame(maxWidth: 320)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(subscriptionManager.isLoading)

                Text("Auto-renews monthly unless cancelled at least 24 hours before the end of the trial or billing period. Lapsed subscribers always keep read-only access to local recordings.")
                    .font(.caption2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 420)
            }
        }
    }
}

// MARK: - 9. Profile Information Window

public struct ProfileInformationWindowView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var oauthStatus: String?
    @State private var isAuthorizing: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var profile: Profile {
        appState.inspectedProfile
    }

    public var body: some View {
        let current = profile
        let hasTokens = appState.oauthManager.hasCredentials(forProfileID: current.id)
        let isActive = current.id == appState.activeProfileID

        VStack(spacing: 0) {
            Form {
                Section("Profile") {
                    TextField("Profile Name", text: Binding(
                        get: { current.name },
                        set: { newValue in
                            var updated = current
                            updated.name = newValue
                            appState.updateProfile(updated)
                        }
                    ))

                    HStack {
                        Text("Status")
                        Spacer()
                        if isActive {
                            Label("Active Profile", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.callout)
                        } else {
                            Button("Set as Active Profile") {
                                appState.selectProfile(id: current.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                Section("YouTube Upload Credentials") {
                    if let channel = current.youtubeChannel {
                        LabeledContent("Connected Channel", value: channel.channelTitle)
                        LabeledContent("Channel ID", value: channel.channelID)
                        LabeledContent("Credentials") {
                            Text(hasTokens ? "Authorized in Keychain" : "Sign-in required on this Mac")
                                .foregroundStyle(hasTokens ? .green : .orange)
                        }

                        HStack(spacing: 10) {
                            Button(hasTokens ? "Switch YouTube Account..." : "Sign In / Reconnect YouTube...") {
                                connectYouTube(for: current)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isAuthorizing)

                            Button("Disconnect", role: .destructive) {
                                try? appState.oauthManager.disconnectProfile(profileID: current.id)
                                var updated = current
                                updated.youtubeChannel = nil
                                appState.updateProfile(updated)
                                oauthStatus = "Disconnected YouTube channel."
                            }
                            .disabled(isAuthorizing)
                        }
                    } else {
                        Text("Connect a Google / YouTube account to upload recordings from \"\(current.name)\". Each profile stores its own isolated OAuth credentials in Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Button("Connect YouTube Channel (OAuth + PKCE)") {
                            connectYouTube(for: current)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isAuthorizing)
                    }

                    if let oauthStatus {
                        Text(oauthStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Recording & Output") {
                    Picker("Resolution", selection: Binding(
                        get: { current.resolution },
                        set: { val in
                            var updated = current
                            updated.resolution = val
                            appState.updateProfile(updated)
                        }
                    )) {
                        Text("1080p 30fps").tag(VideoResolution.fhd1080p30)
                        Text("1080p 60fps").tag(VideoResolution.fhd1080p60)
                        Text("4K 30fps").tag(VideoResolution.uhd4K30)
                        Text("YouTube Short - 1080 × 1920 9:16 Vertical (30fps)").tag(VideoResolution.youtubeShort1080x1920p30)
                        Text("YouTube Short - 1080 × 1920 9:16 Vertical (60fps)").tag(VideoResolution.youtubeShort1080x1920p60)
                    }

                    Picker("Codec", selection: Binding(
                        get: { current.codec },
                        set: { val in
                            var updated = current
                            updated.codec = val
                            appState.updateProfile(updated)
                        }
                    )) {
                        Text("H.264 (Max Compatibility)").tag(VideoCodec.h264)
                        Text("HEVC (Smaller Files)").tag(VideoCodec.hevc)
                    }

                    Picker("Container", selection: Binding(
                        get: { current.container },
                        set: { val in
                            var updated = current
                            updated.container = val
                            appState.updateProfile(updated)
                        }
                    )) {
                        Text("Fragmented .mov (Crash-Safe Default)").tag(RecordingContainer.movFragmented)
                        Text(".mp4").tag(RecordingContainer.mp4)
                    }

                    Toggle("Auto-Transcribe & Draft Metadata After Recording", isOn: Binding(
                        get: { current.autoTranscribeAfterRecording },
                        set: { val in
                            var updated = current
                            updated.autoTranscribeAfterRecording = val
                            appState.updateProfile(updated)
                        }
                    ))

                    HStack {
                        Text("Output Folder")
                        Spacer()
                        Text(current.outputFolderBookmark == nil ? "Not Selected" : (AppState.outputFolderPath(for: current.outputFolderBookmark) ?? "Configured"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(AppState.outputFolderPath(for: current.outputFolderBookmark) ?? "")
                            .foregroundStyle(.secondary)
                        Button("Choose...") {
                            _ = appState.chooseOutputFolder(forProfileID: current.id)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("Save Profile to File...") {
                    appState.exportProfileToFile(current)
                }

                Spacer()

                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [])
            }
            .padding(12)
        }
        .frame(minWidth: 500, minHeight: 480)
        .onChange(of: current.id) { _, _ in
            oauthStatus = nil
        }
    }

    private func connectYouTube(for targetProfile: Profile) {
        let profileID = targetProfile.id
        isAuthorizing = true
        oauthStatus = "Opening Google sign-in..."
        Task {
            defer { isAuthorizing = false }
            do {
                let auth = try await appState.oauthManager.authorizeProfile(profileID: profileID)
                if let conflict = GoogleOAuthManager.conflictingProfileName(
                    forChannelID: auth.channelID,
                    excludingProfileID: profileID,
                    in: appState.profiles
                ) {
                    oauthStatus = "Connected \(auth.channelTitle) (Note: also linked to profile \"\(conflict)\")."
                } else {
                    oauthStatus = "Connected \(auth.channelTitle)."
                }
                if var updated = appState.profiles.first(where: { $0.id == profileID }) {
                    updated.youtubeChannel = YouTubeChannelConfig(
                        channelID: auth.channelID,
                        channelTitle: auth.channelTitle
                    )
                    appState.updateProfile(updated)
                }
            } catch {
                oauthStatus = "Sign-in failed: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Resizable Multi-Line Text Container (Bottom-Right Resize Grip)

struct VerticalResizableBox<Content: View>: View {
    let minHeight: CGFloat
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content

    @State private var height: CGFloat
    @State private var dragStartHeight: CGFloat? = nil

    init(
        initialHeight: CGFloat,
        minHeight: CGFloat = 60,
        maxHeight: CGFloat = 520,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.content = content
        _height = State(initialValue: max(minHeight, min(maxHeight, initialHeight)))
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            content()
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)

            ResizeGripHandle()
                .padding(3)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering {
                        NSCursor.resizeUpDown.push()
                    } else {
                        NSCursor.pop()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            if dragStartHeight == nil {
                                dragStartHeight = height
                            }
                            let start = dragStartHeight ?? height
                            height = max(minHeight, min(maxHeight, start + value.translation.height))
                        }
                        .onEnded { _ in
                            dragStartHeight = nil
                        }
                )
                .help("Drag vertically to resize")
        }
    }
}

private struct ResizeGripHandle: View {
    var body: some View {
        Canvas { ctx, size in
            let stroke = StrokeStyle(lineWidth: 1.1, lineCap: .round)
            let color = Color.secondary.opacity(0.65)
            let offsets: [CGFloat] = [3, 6.5, 10]
            for d in offsets {
                var p = Path()
                p.move(to: CGPoint(x: size.width - d, y: size.height))
                p.addLine(to: CGPoint(x: size.width, y: size.height - d))
                ctx.stroke(p, with: .color(color), style: stroke)
            }
        }
        .frame(width: 12, height: 12)
    }
}

struct ResizablePlainTextEditor: View {
    @Binding var text: String
    let placeholder: String
    let initialHeight: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat

    init(
        text: Binding<String>,
        placeholder: String = "",
        initialHeight: CGFloat = 90,
        minHeight: CGFloat = 60,
        maxHeight: CGFloat = 420
    ) {
        self._text = text
        self.placeholder = placeholder
        self.initialHeight = initialHeight
        self.minHeight = minHeight
        self.maxHeight = maxHeight
    }

    var body: some View {
        VerticalResizableBox(initialHeight: initialHeight, minHeight: minHeight, maxHeight: maxHeight) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor))

                if text.isEmpty && !placeholder.isEmpty {
                    Text(placeholder)
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
        )
    }
}

// MARK: - Arrow-Steppable Integer Field for Queue Release Offset (`↑`/`↓` ±1, `⇧↑`/`⇧↓` ±10)

private struct QueueNumericStepperField: NSViewRepresentable {
    let value: Int
    let range: ClosedRange<Int>
    let onChange: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.alignment = .right
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.stringValue = "\(value)"
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.currentEditor() == nil {
            let text = "\(value)"
            if nsView.stringValue != text {
                nsView.stringValue = text
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QueueNumericStepperField

        init(parent: QueueNumericStepperField) {
            self.parent = parent
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            commit(from: field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = control as? NSTextField else { return false }
            let isShift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            let step = isShift ? 10 : 1
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                applyStep(step, to: field)
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                applyStep(-step, to: field)
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                commit(from: field)
                return true
            }
            return false
        }

        private func applyStep(_ delta: Int, to field: NSTextField) {
            let current = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) ?? parent.value
            let clamped = max(parent.range.lowerBound, min(parent.range.upperBound, current + delta))
            field.stringValue = "\(clamped)"
            parent.onChange(clamped)
        }

        private func commit(from field: NSTextField) {
            let parsed = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) ?? parent.value
            let clamped = max(parent.range.lowerBound, min(parent.range.upperBound, parsed))
            field.stringValue = "\(clamped)"
            parent.onChange(clamped)
        }
    }
}

// MARK: - Resizable macOS Sheet Window Helper

/// Enables interactive window resizing on macOS `.sheet(...)` modals while enforcing a minimum size.
private struct ResizableSheetWindowAccessor: NSViewRepresentable {
    let minSize: CGSize

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let targetMinSize = minSize
        Task { @MainActor [weak view] in
            Self.configure(view?.window, minSize: targetMinSize, clearInitialFocus: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let targetMinSize = minSize
        Task { @MainActor [weak nsView] in
            Self.configure(nsView?.window, minSize: targetMinSize, clearInitialFocus: false)
        }
    }

    @MainActor
    private static func configure(_ window: NSWindow?, minSize: CGSize, clearInitialFocus: Bool) {
        guard let window else { return }
        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
        window.contentMinSize = minSize
        if clearInitialFocus {
            DispatchQueue.main.async {
                window.makeFirstResponder(nil)
            }
        }
        window.minSize = minSize
    }
}

// MARK: - AI Generated Metadata Draft Editor Modal

private struct AIMetadataDraftEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var draftTitle: String
    @State private var draftDescription: String
    @State private var draftSynopsis: String
    @State private var draftTranscript: String
    @State private var statusBanner: String? = nil
    @State private var showMetadataPromptEditor: Bool = false

    let currentMetadataPrompt: () -> String
    let onSaveGlobalMetadataPrompt: (String) -> Void
    let onSetVideoTitle: (String) -> Void
    let onSetVideoDescription: (String) -> Void
    let onAppendSynopsisToThumbnailPrompt: (String) -> Void
    let onSaveAIDrafts: (String, String, String, String) -> Void

    private static let maxSynopsisChars = 5_000
    private static let maxTranscriptChars = 500_000

    init(
        initialTitle: String,
        initialDescription: String,
        initialSynopsis: String,
        initialTranscript: String,
        currentMetadataPrompt: @escaping () -> String,
        onSaveGlobalMetadataPrompt: @escaping (String) -> Void,
        onSetVideoTitle: @escaping (String) -> Void,
        onSetVideoDescription: @escaping (String) -> Void,
        onAppendSynopsisToThumbnailPrompt: @escaping (String) -> Void,
        onSaveAIDrafts: @escaping (String, String, String, String) -> Void
    ) {
        _draftTitle = State(initialValue: initialTitle)
        _draftDescription = State(initialValue: initialDescription)
        _draftSynopsis = State(initialValue: initialSynopsis)
        _draftTranscript = State(initialValue: initialTranscript)
        self.currentMetadataPrompt = currentMetadataPrompt
        self.onSaveGlobalMetadataPrompt = onSaveGlobalMetadataPrompt
        self.onSetVideoTitle = onSetVideoTitle
        self.onSetVideoDescription = onSetVideoDescription
        self.onAppendSynopsisToThumbnailPrompt = onAppendSynopsisToThumbnailPrompt
        self.onSaveAIDrafts = onSaveAIDrafts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("AI Generated Metadata Drafts", systemImage: "sparkles")
                    .font(.headline)

                Button {
                    showMetadataPromptEditor = true
                } label: {
                    Image(systemName: "gearshape")
                        .symbolRenderingMode(.monochrome)
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .help("Edit the global AI metadata generation prompt")

                Spacer()
                if let banner = statusBanner {
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // 1. Video Title
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Video Title")
                                .font(.subheadline.bold())
                            Spacer()
                            Text("\(draftTitle.count) / \(YouTubeTitleValidator.maxCharacters) chars")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(draftTitle.count > YouTubeTitleValidator.maxCharacters ? .red : .secondary)
                        }
                        TextField("AI-generated video title...", text: $draftTitle)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: draftTitle) { _, newVal in
                                if newVal.count > YouTubeTitleValidator.maxCharacters {
                                    draftTitle = YouTubeTitleValidator.clamp(newVal)
                                }
                            }
                        HStack(spacing: 8) {
                            Button("Set as Video Title") {
                                onSetVideoTitle(draftTitle)
                                statusBanner = "Video Title updated."
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Save File...") {
                                saveTextToFile(draftTitle, defaultFilename: "video-title.txt")
                            }
                            .controlSize(.small)

                            Button("Load File...") {
                                loadTextFromFile(maxChars: YouTubeTitleValidator.maxCharacters, fieldName: "Video Title") { loaded in
                                    draftTitle = loaded
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    // 2. Video Description
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Video Description")
                                .font(.subheadline.bold())
                            Spacer()
                            Text("\(draftDescription.count) / \(YouTubeDescriptionValidator.maxUTF8Bytes) chars")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(draftDescription.count > YouTubeDescriptionValidator.maxUTF8Bytes ? .red : .secondary)
                        }
                        ResizablePlainTextEditor(
                            text: $draftDescription,
                            placeholder: "AI-generated video description...",
                            initialHeight: 110,
                            minHeight: 70,
                            maxHeight: 300
                        )
                        HStack(spacing: 8) {
                            Button("Set as Video Description") {
                                onSetVideoDescription(draftDescription)
                                statusBanner = "Video Description updated."
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Save File...") {
                                saveTextToFile(draftDescription, defaultFilename: "video-description.txt")
                            }
                            .controlSize(.small)

                            Button("Load File...") {
                                loadTextFromFile(maxChars: YouTubeDescriptionValidator.maxUTF8Bytes, fieldName: "Video Description") { loaded in
                                    draftDescription = loaded
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    // 3. Video Synopsis
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Video Synopsis")
                                .font(.subheadline.bold())
                            Spacer()
                            Text("\(draftSynopsis.count) chars")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ResizablePlainTextEditor(
                            text: $draftSynopsis,
                            placeholder: "AI-generated video synopsis...",
                            initialHeight: 85,
                            minHeight: 60,
                            maxHeight: 240
                        )
                        HStack(spacing: 8) {
                            Button("Add Synopsis to AI Thumbnail Prompt") {
                                onAppendSynopsisToThumbnailPrompt(draftSynopsis)
                                statusBanner = "Appended synopsis to AI Thumbnail Prompt."
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Save File...") {
                                saveTextToFile(draftSynopsis, defaultFilename: "video-synopsis.txt")
                            }
                            .controlSize(.small)

                            Button("Load File...") {
                                loadTextFromFile(maxChars: Self.maxSynopsisChars, fieldName: "Video Synopsis") { loaded in
                                    draftSynopsis = loaded
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    // 4. Transcription (larger, vertically resizable)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Transcription")
                                .font(.subheadline.bold())
                            Spacer()
                            Text("\(draftTranscript.count) chars")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ResizablePlainTextEditor(
                            text: $draftTranscript,
                            placeholder: "No transcription yet. Run Transcribe & Draft Metadata or load a transcript file...",
                            initialHeight: 210,
                            minHeight: 120,
                            maxHeight: 520
                        )
                        HStack(spacing: 8) {
                            Button("Save File...") {
                                saveTextToFile(draftTranscript, defaultFilename: "transcript.txt")
                            }
                            .controlSize(.small)

                            Button("Load File...") {
                                loadTextFromFile(maxChars: Self.maxTranscriptChars, fieldName: "Transcription") { loaded in
                                    draftTranscript = loaded
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Divider()

            HStack {
                Spacer()
                Button("Close") {
                    onSaveAIDrafts(draftTitle, draftDescription, draftSynopsis, draftTranscript)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(minWidth: 580, idealWidth: 680, minHeight: 520, idealHeight: 680)
        .background(ResizableSheetWindowAccessor(minSize: CGSize(width: 580, height: 520)))
        .sheet(isPresented: $showMetadataPromptEditor) {
            AIMetadataPromptEditorSheet(
                initialPrompt: currentMetadataPrompt(),
                onApplyGlobally: { updatedPrompt in
                    onSaveGlobalMetadataPrompt(updatedPrompt)
                    statusBanner = "Saved global metadata generation prompt."
                }
            )
        }
    }

    private func saveTextToFile(_ text: String, defaultFilename: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultFilename
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                statusBanner = "Saved \(url.lastPathComponent)."
            } catch {
                statusBanner = "Save failed: \(error.localizedDescription)"
            }
        }
    }

    private func loadTextFromFile(maxChars: Int, fieldName: String, onLoaded: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let raw = try String(contentsOf: url, encoding: .utf8)
                if raw.count > maxChars {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "\(fieldName) exceeds the \(maxChars)-character limit (\(raw.count) chars)."
                    alert.informativeText = "Truncate to the first \(maxChars) characters?"
                    alert.addButton(withTitle: "Truncate & Load")
                    alert.addButton(withTitle: "Cancel")
                    if alert.runModal() == .alertFirstButtonReturn {
                        onLoaded(String(raw.prefix(maxChars)))
                        statusBanner = "Loaded & truncated \(url.lastPathComponent)."
                    }
                } else {
                    onLoaded(raw)
                    statusBanner = "Loaded \(url.lastPathComponent)."
                }
            } catch {
                statusBanner = "Load failed: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Global AI Metadata Generation Prompt Editor Modal

private struct AIMetadataPromptEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let initialPrompt: String
    let onApplyGlobally: (String) -> Void

    @State private var draftPrompt: String
    @State private var statusMessage: String? = nil

    init(
        initialPrompt: String,
        onApplyGlobally: @escaping (String) -> Void
    ) {
        self.initialPrompt = initialPrompt
        self.onApplyGlobally = onApplyGlobally
        _draftPrompt = State(initialValue: initialPrompt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AI Metadata Generation Prompt (Global)", systemImage: "gearshape")
                    .font(.headline)
                Spacer()
                if let status = statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .font(.callout)
                Text("Editing this prompt may lead to unexpected results. If you have problems after editing, reset to the App Default prompt.")
                    .font(.caption)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(10)
            .background(Color.yellow.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.yellow.opacity(0.6), lineWidth: 1)
            )

            Text("Applies globally to all profiles. Placeholders: {{TRANSCRIPT}} and {{CHANNEL_CONTEXT}}.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $draftPrompt)
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                )

            Divider()

            HStack(spacing: 8) {
                Button("Reset to App Default") {
                    draftPrompt = BYOKMetadataDrafter.defaultMetadataPromptTemplate
                    statusMessage = "Loaded App Default prompt."
                }

                Button("Revert") {
                    draftPrompt = initialPrompt
                    statusMessage = "Reverted to original prompt."
                }
                .disabled(draftPrompt == initialPrompt)

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Apply Globally") {
                    onApplyGlobally(draftPrompt)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 620, idealWidth: 680, minHeight: 420, idealHeight: 500)
        .background(ResizableSheetWindowAccessor(minSize: CGSize(width: 620, height: 420)))
    }
}

// MARK: - Editable Auto-Generate AI Thumbnail Prompt Script Modal

private struct AutoThumbnailPromptEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let provider: AIImageProvider
    let profileName: String
    let initialPrompt: String
    let allowThisVideoOnly: Bool
    let onApplyThisVideoOnly: ((String) -> Void)?
    let onApplyProfileFuture: (String) -> Void
    let onApplyGlobalFuture: (String) -> Void

    @State private var draftPrompt: String
    @State private var statusMessage: String? = nil

    init(
        provider: AIImageProvider,
        profileName: String,
        initialPrompt: String,
        allowThisVideoOnly: Bool,
        onApplyThisVideoOnly: ((String) -> Void)?,
        onApplyProfileFuture: @escaping (String) -> Void,
        onApplyGlobalFuture: @escaping (String) -> Void
    ) {
        self.provider = provider
        self.profileName = profileName
        self.initialPrompt = initialPrompt
        self.allowThisVideoOnly = allowThisVideoOnly
        self.onApplyThisVideoOnly = onApplyThisVideoOnly
        self.onApplyProfileFuture = onApplyProfileFuture
        self.onApplyGlobalFuture = onApplyGlobalFuture
        _draftPrompt = State(initialValue: initialPrompt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Auto-Generate AI Thumbnail Prompt (\(provider.displayName))", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                if let status = statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("Customize the prompt script used when Auto-Generating AI Thumbnails with \(provider.displayName). Profile: \(profileName).")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $draftPrompt)
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                )

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if allowThisVideoOnly {
                        Button("Apply to This Video Only...") {
                            if confirmAlert(message: "Are you sure you want to apply this to the current video?") {
                                onApplyThisVideoOnly?(draftPrompt)
                                dismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button("Apply to Future Videos in Profile...") {
                        let msg = allowThisVideoOnly
                            ? "Are you sure you want to use this on future videos in this profile (but not this one)?"
                            : "Are you sure you want to use this on future videos in the current active profile?"
                        if confirmAlert(message: msg) {
                            onApplyProfileFuture(draftPrompt)
                            statusMessage = "Saved default prompt for profile \"\(profileName)\"."
                        }
                    }

                    Button("Apply to All Future Videos Globally...") {
                        let msg = allowThisVideoOnly
                            ? "Are you sure you want to use this on future videos in ALL PROFILES (but not this one)?"
                            : "Are you sure you want to use this on future videos in ALL PROFILES?"
                        if confirmAlert(message: msg) {
                            onApplyGlobalFuture(draftPrompt)
                            statusMessage = "Saved global default prompt for \(provider.displayName)."
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button("Reset to Default") {
                        draftPrompt = AIThumbnailGenerator.defaultAutoThumbnailPromptScript
                        statusMessage = "Loaded app default prompt."
                    }

                    Button("Revert") {
                        draftPrompt = initialPrompt
                        statusMessage = "Reverted to original prompt."
                    }
                    .disabled(draftPrompt == initialPrompt)

                    Spacer()

                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 620, idealWidth: 680, minHeight: 380, idealHeight: 460)
        .background(ResizableSheetWindowAccessor(minSize: CGSize(width: 620, height: 380)))
    }

    private func confirmAlert(message: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
