import SwiftUI

/// Floating Live Comments panel (`Window → Live Comments Window` / `Stream → Show Live Comments`).
/// Displays real-time YouTube Live Chat messages & Super Chats, supports Ecamm-style click-to-highlight
/// lower-third overlays, and lets creators add a Scrolling Live Chat layer object to their scene.
public struct LiveCommentsPanelView: View {
    @Bindable var appState: AppState
    @State private var manualVideoInput: String = ""
    @State private var isConnectingManualChat: Bool = false
    @State private var manualError: String?

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Top Status & Highlight Banner
            headerBar
            Divider()

            // Manual YouTube Video / Live URL Connect Bar (for Custom RTMP streams or external broadcasts)
            if !appState.isPollingLiveChat {
                manualConnectBar
                Divider()
            }

            // Highlighted Comment Banner (when a comment is currently shown on screen)
            if let highlighted = appState.highlightedChatMessage {
                highlightedBanner(highlighted)
                Divider()
            }

            // Live Chat Message Feed
            if appState.liveChatMessages.isEmpty {
                emptyStateView
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(appState.liveChatMessages) { msg in
                                commentRow(msg)
                                    .id(msg.id)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: appState.liveChatMessages.last?.id) { _, lastID in
                        if let lastID {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(lastID, anchor: .bottom)
                            }
                        }
                    }
                }
            }

            Divider()

            // Bottom Studio Controls Bar
            bottomActionsBar
        }
        .frame(minWidth: 340, minHeight: 380)
    }

    // MARK: - Subviews

    private var headerBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(appState.isPollingLiveChat ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text(appState.isPollingLiveChat ? "YouTube Live Chat Connected" : "Live Comments")
                    .font(.headline)
                if let status = appState.liveChatStatusMessage {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if appState.isPollingLiveChat {
                Button("Disconnect") {
                    appState.stopLiveChatPolling()
                    appState.liveChatStatusMessage = "Disconnected from Live Chat"
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var manualConnectBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Paste YouTube Live URL or Video ID…", text: $manualVideoInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit {
                        connectManualChat()
                    }

                Button {
                    connectManualChat()
                } label: {
                    if isConnectingManualChat {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 56)
                    } else {
                        Text("Connect")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isConnectingManualChat || manualVideoInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let err = manualError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(Color.red)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func highlightedBanner(_ message: LiveChatMessage) -> some View {
        HStack(spacing: 8) {
            Text("ON SCREEN")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.blue, in: Capsule())

            Text("\(message.authorName): \(message.messageText)")
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer()

            Button("Hide") {
                appState.clearHighlightedChatMessage()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.blue.opacity(0.10))
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text("No Live Comments Yet")
                .font(.headline)
            Text("Start a One-Click YouTube Live stream or connect a YouTube Live URL above. Click any comment to display it as an on-screen overlay card.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 8) {
                Button("Add Test Comment") {
                    appState.injectSampleLiveChatMessage(isSuperChat: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Add Test Super Chat") {
                    appState.injectSampleLiveChatMessage(isSuperChat: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func commentRow(_ msg: LiveChatMessage) -> some View {
        let isHighlighted = appState.highlightedChatMessage?.id == msg.id
        let rowFill: Color = {
            if isHighlighted {
                return Color.blue.opacity(0.20)
            }
            if msg.isSuperChat {
                return Color.yellow.opacity(0.16)
            }
            return Color.primary.opacity(0.05)
        }()

        let borderColor: Color = {
            if isHighlighted {
                return Color.blue
            }
            if msg.isSuperChat {
                return Color.orange.opacity(0.75)
            }
            return Color.clear
        }()

        return Button {
            appState.toggleHighlightChatMessage(msg)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(msg.authorName)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(msg.isOwner ? Color.orange : (msg.isModerator ? Color.cyan : Color.primary))

                    if let badge = msg.roleBadgeLabel {
                        Text(badge)
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(msg.isOwner ? Color.orange : (msg.isModerator ? Color.blue : Color.green), in: Capsule())
                    }

                    if msg.isSuperChat, let amt = msg.superChatAmountDisplay {
                        Text(amt)
                            .font(.caption2.weight(.heavy))
                            .foregroundStyle(Color.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.yellow, in: Capsule())
                    }

                    Spacer()

                    if isHighlighted {
                        Text("ON SCREEN")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue, in: Capsule())
                    }
                }

                Text(msg.messageText)
                    .font(.callout)
                    .foregroundStyle(Color.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(borderColor, lineWidth: isHighlighted ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .help(isHighlighted ? "Click to hide this comment from your live video" : "Click to show this comment as an on-screen lower-third overlay")
    }

    private var bottomActionsBar: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Add Chat Layer to Current Scene") {
                    if appState.editableScene.sourceMode != .videoFile {
                        appState.setSourceMode(.videoFile)
                    }
                    appState.addLiveChatOverlay(scope: .scene)
                }
                Button("Add Chat Layer to All Scenes") {
                    if appState.editableScene.sourceMode != .videoFile {
                        appState.setSourceMode(.videoFile)
                    }
                    appState.addLiveChatOverlay(scope: .global)
                }
            } label: {
                Label("Chat Layer", systemImage: "plus.bubble")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .help("Add a scrolling Live Chat overlay layer to your composition")

            Menu {
                Button("Add Test Comment") {
                    appState.injectSampleLiveChatMessage(isSuperChat: false)
                }
                Button("Add Test Super Chat") {
                    appState.injectSampleLiveChatMessage(isSuperChat: true)
                }
            } label: {
                Label("Test", systemImage: "sparkles")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .help("Inject a sample comment to preview overlay placement")

            Spacer()

            Button("Clear") {
                appState.clearLiveChatMessages()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(appState.liveChatMessages.isEmpty && appState.highlightedChatMessage == nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func connectManualChat() {
        let input = manualVideoInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        manualError = nil
        isConnectingManualChat = true
        Task { @MainActor in
            defer { isConnectingManualChat = false }
            do {
                try await appState.connectLiveChat(videoURLOrID: input)
                manualVideoInput = ""
            } catch {
                manualError = error.localizedDescription
            }
        }
    }
}
