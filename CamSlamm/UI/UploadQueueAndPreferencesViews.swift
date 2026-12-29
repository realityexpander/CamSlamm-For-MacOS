import AppKit
import StoreKit
import SwiftUI

// MARK: - 6. Upload Queue Window

public struct UploadQueueWindowView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var selectedItemID: UUID?
    @State private var actionError: String?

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

    public var body: some View {
        HSplitView {
            // Left: Recordings Queue List
            List(selection: $selectedItemID) {
                ForEach(appState.uploadQueueManager.items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.title)
                                .font(.headline)
                                .lineLimit(1)
                            Spacer()
                            statusBadge(for: item.status)
                        }
                        HStack {
                            Text(ByteCountFormatter.string(fromByteCount: item.fileSizeBytes, countStyle: .file))
                            Text("•")
                            Text(item.createdAt, style: .relative)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if item.status == .uploading {
                            ProgressView(value: appState.uploadQueueManager.progressByItemID[item.id] ?? 0)
                        }
                    }
                    .padding(.vertical, 4)
                    .tag(item.id)
                }
            }
            .frame(minWidth: 250, maxWidth: 320)

            // Right: Metadata, Transcription, AI Thumbnail & Upload Actions
            if let item = selectedItem {
                UploadQueueItemInspector(
                    appState: appState,
                    item: item,
                    actionError: $actionError
                )
            } else {
                ContentUnavailableView(
                    "No Recordings in Queue",
                    systemImage: "tray",
                    description: Text("Stop a recording to add a draft here for review and YouTube upload.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 740, minHeight: 480)
        .onAppear {
            appState.openWindowHandler = { [openWindow] windowID in
                openWindow(id: windowID)
            }
        }
        .onChange(of: appState.pendingOpenPreferencesRequest) { _, _ in
            openWindow(id: CamSlammWindowID.preferences)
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

private struct UploadQueueItemInspector: View {
    @Bindable var appState: AppState
    let item: UploadQueueItem
    @Binding var actionError: String?

    @State private var title: String = ""
    @State private var descriptionText: String = ""
    @State private var tagsText: String = ""
    @State private var privacyStatus: YouTubePrivacyStatus = .private
    @State private var categoryID: String = "22"
    @State private var thumbnailConcept: String = ""
    @State private var thumbnailNSImage: NSImage?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let err = actionError ?? item.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }

                // Thumbnail Preview + AI Actions
                HStack(alignment: .top, spacing: 14) {
                    Group {
                        if let nsImage = thumbnailNSImage {
                            Image(nsImage: nsImage)
                                .resizable()
                                .aspectRatio(16 / 9, contentMode: .fill)
                        } else {
                            ZStack {
                                Color.secondary.opacity(0.15)
                                VStack(spacing: 4) {
                                    Image(systemName: "photo")
                                        .font(.title2)
                                    Text("No Thumbnail")
                                        .font(.caption)
                                }
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: 224, height: 126)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 8) {
                        Button("Transcribe & Draft Metadata") {
                            runTranscribeAndDraft()
                        }
                        .disabled(item.status == .transcribing || item.status == .uploading)

                        Button("Generate AI Thumbnail (1280×720)") {
                            runGenerateThumbnail()
                        }
                        .disabled(item.status == .generatingThumbnail || item.status == .uploading)

                        Button("Reveal Recording in Finder") {
                            revealInFinder()
                        }

                        if let videoID = item.uploadedVideoID,
                           let studioURL = URL(string: "https://studio.youtube.com/video/\(videoID)/edit") {
                            Link("Open in YouTube Studio", destination: studioURL)
                        }
                    }
                }

                Divider()

                // Editable Metadata
                TextField("Video Title", text: $title)
                    .textFieldStyle(.roundedBorder)

                TextField("Thumbnail Concept / Hook (2–4 words)", text: $thumbnailConcept)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Picker("Privacy", selection: $privacyStatus) {
                        Text("Private").tag(YouTubePrivacyStatus.private)
                        Text("Unlisted").tag(YouTubePrivacyStatus.unlisted)
                        Text("Public").tag(YouTubePrivacyStatus.public)
                    }
                    .frame(maxWidth: 200)

                    TextField("Category ID", text: $categoryID)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 120)
                }

                TextField("Tags (comma separated)", text: $tagsText)
                    .textFieldStyle(.roundedBorder)

                Text("Description")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                TextEditor(text: $descriptionText)
                    .font(.body)
                    .frame(minHeight: 110)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))

                HStack {
                    Button("Save Draft") {
                        saveEdits()
                    }

                    Spacer()

                    Button(role: .destructive) {
                        Task { try? await appState.uploadQueueManager.removeItem(id: item.id) }
                    } label: {
                        Text("Remove from Queue")
                    }

                    Button {
                        triggerUpload()
                    } label: {
                        Label(
                            item.status == .uploaded ? "Uploaded" : "Upload to YouTube",
                            systemImage: "arrow.up.circle.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(item.status == .uploading || item.status == .uploaded)
                }
            }
            .padding(16)
        }
        .onAppear { syncFieldsFromItem() }
        .onChange(of: item.id) { _, _ in syncFieldsFromItem() }
        .onChange(of: item.localThumbnailFilename) { _, _ in loadThumbnailPreview() }
    }

    private func syncFieldsFromItem() {
        title = item.title
        descriptionText = item.description
        tagsText = item.tags.joined(separator: ", ")
        privacyStatus = item.privacyStatus
        categoryID = item.categoryID
        thumbnailConcept = item.thumbnailPromptConcept ?? ""
        actionError = nil
        loadThumbnailPreview()
    }

    private func buildEditedItem() -> UploadQueueItem {
        var copy = item
        copy.title = title
        copy.description = descriptionText
        copy.tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        copy.privacyStatus = privacyStatus
        copy.categoryID = categoryID
        copy.thumbnailPromptConcept = thumbnailConcept.isEmpty ? nil : thumbnailConcept
        return copy
    }

    private func saveEdits() {
        let updated = buildEditedItem()
        Task {
            try? await appState.uploadQueueManager.updateItem(updated)
        }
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
                _ = try await appState.uploadQueueManager.uploadItem(id: updated.id)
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
        let profile = appState.profiles.first(where: { $0.id == item.profileID }) ?? appState.activeProfile
        Task {
            do {
                let updated = try await appState.uploadQueueManager.transcribeAndDraftMetadata(
                    itemID: item.id,
                    profile: profile,
                    metadataDrafter: BYOKMetadataDrafter()
                )
                title = updated.title
                descriptionText = updated.description
                tagsText = updated.tags.joined(separator: ", ")
                thumbnailConcept = updated.thumbnailPromptConcept ?? ""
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
        let edited = buildEditedItem()
        let profile = appState.profiles.first(where: { $0.id == item.profileID }) ?? appState.activeProfile
        Task {
            do {
                try await appState.uploadQueueManager.updateItem(edited)
                _ = try await appState.uploadQueueManager.generateThumbnail(
                    itemID: edited.id,
                    profile: profile
                )
                loadThumbnailPreview()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func loadThumbnailPreview() {
        guard let filename = item.localThumbnailFilename else {
            thumbnailNSImage = nil
            return
        }
        Task {
            if let dir = try? await appState.store.thumbnailsDirectory() {
                let url = dir.appendingPathComponent(filename)
                thumbnailNSImage = NSImage(contentsOf: url)
            }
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
            Self.configure(window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor [weak nsView] in
            guard let window = nsView?.window else { return }
            Self.configure(window)
        }
    }

    @MainActor
    private static func configure(_ window: NSWindow) {
        if window.title != "Preferences" {
            window.title = "Preferences"
        }
        if window.titleVisibility != .visible {
            window.titleVisibility = .visible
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

                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                                .fontWeight(isActive ? .semibold : .regular)
                            HStack(spacing: 8) {
                                Text("\(profile.scenes.count) scene\(profile.scenes.count == 1 ? "" : "s")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let yt = profile.youtubeChannel {
                                    Label(
                                        hasTokens ? yt.channelTitle : "\(yt.channelTitle) (Reconnect Required)",
                                        systemImage: hasTokens ? "play.rectangle.fill" : "exclamationmark.triangle"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(hasTokens ? .green : .orange)
                                } else {
                                    Text("No YouTube channel linked")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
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
                        let created = appState.createProfile(name: "Channel \(appState.profiles.count + 1)")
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
                Text("1080p 60fps").tag(VideoResolution.fhd1080p60)
                Text("4K 30fps").tag(VideoResolution.uhd4K30)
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
                SecureField("Gemini API Key", text: $geminiKey)
                SecureField("OpenAI API Key", text: $openAIKey)
                HStack {
                    Button("Save API Keys to Keychain") {
                        do {
                            if !geminiKey.isEmpty { try KeychainStore.saveAPIKey(geminiKey, provider: .gemini) }
                            if !openAIKey.isEmpty { try KeychainStore.saveAPIKey(openAIKey, provider: .openAI) }
                            keyStatus = "API keys saved securely in Keychain."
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
                        Text("1080p 60fps").tag(VideoResolution.fhd1080p60)
                        Text("4K 30fps").tag(VideoResolution.uhd4K30)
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
