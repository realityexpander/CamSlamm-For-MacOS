import SwiftUI

/// Simple, low-friction Go Live setup modal supporting One-Click YouTube Live (OAuth),
/// Custom RTMP/RTMPS destinations, Pre-Stream Connection Speed Test, 3-choice Quality presets,
/// and simultaneous local co-recording.
public struct StreamSetupSheetView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var destinationMode: StreamDestinationMode = .youtubeOneClick
    @State private var youtubeLiveTitle: String = ""
    @State private var youtubeLiveDescription: String = ""
    @State private var youtubeLivePrivacy: YouTubePrivacyStatus = .unlisted

    @State private var platformPreset: StreamPlatformPreset = .youtubeRTMPS
    @State private var serverURL: String = StreamPlatformPreset.youtubeRTMPS.defaultServerURL
    @State private var streamKey: String = ""
    @State private var revealStreamKey: Bool = false

    @State private var qualityPreset: StreamQualityPreset = .auto
    @State private var recordLocalCopy: Bool = true
    @State private var showAdvanced: Bool = false
    @State private var useCustomVideoBitrate: Bool = false
    @State private var customVideoBitrateKbps: Int = 5_500
    @State private var audioBitrateKbps: Int = 160

    @State private var isStartingBroadcast: Bool = false
    @State private var validationError: String?

    public init(appState: AppState) {
        self.appState = appState
    }

    private var resolvedEncodingProfile: StreamQualityPreset.EncodingProfile {
        qualityPreset.resolvedProfile(
            for: appState.effectiveOutputResolution,
            customVideoBitrateKbps: useCustomVideoBitrate ? customVideoBitrateKbps : nil,
            audioBitrateKbps: audioBitrateKbps
        )
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Header
                HStack(spacing: 10) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Color.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Go Live")
                            .font(.title3.weight(.semibold))
                        Text("Profile: \(appState.activeProfile.name) • Output: \(appState.effectiveOutputResolution.titleDisplayString)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                // Destination Mode Picker
                Picker("Destination Mode", selection: $destinationMode) {
                    ForEach(StreamDestinationMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .onChange(of: destinationMode) { _, _ in
                    validationError = nil
                }

                Divider()

                // Destination Section
                if destinationMode == .youtubeOneClick {
                    youtubeOneClickSection
                } else {
                    customRTMPSection
                }

                Divider()

                // Quality & Co-Recording
                VStack(alignment: .leading, spacing: 10) {
                    Text("Stream Quality")
                        .font(.headline)

                    HStack {
                        Text("Quality:")
                            .frame(width: 90, alignment: .trailing)
                        Picker("Quality", selection: $qualityPreset) {
                            ForEach(StreamQualityPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .onChange(of: qualityPreset) { _, _ in
                            useCustomVideoBitrate = false
                        }
                    }

                    let profile = resolvedEncodingProfile
                    Text("\(profile.width)×\(profile.height) • \(profile.targetFPS) fps • Up to \(profile.ceilingBitrateKbps) kbps H.264 + \(profile.audioBitrateKbps) kbps AAC (Adaptive Bitrate enabled)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 96)

                    Toggle("Record high-quality local copy", isOn: $recordLocalCopy)
                        .padding(.leading, 96)
                        .padding(.top, 2)

                    Text("Saves a local recording to your Upload Queue even if upload bandwidth fluctuates.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 114)
                }

                Divider()

                // Pre-Stream Connection Speed Test
                connectionSpeedTestSection

                // Optional Advanced Disclosure
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Toggle("Custom Video Bitrate Ceiling:", isOn: $useCustomVideoBitrate)
                            if useCustomVideoBitrate {
                                TextField("kbps", value: $customVideoBitrateKbps, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 80)
                                Text("kbps (800–25,000)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack {
                            Text("Audio Bitrate:")
                            Picker("Audio Bitrate", selection: $audioBitrateKbps) {
                                Text("128 kbps").tag(128)
                                Text("160 kbps (Recommended)").tag(160)
                                Text("192 kbps").tag(192)
                            }
                            .labelsHidden()
                            .frame(width: 190)
                        }
                    }
                    .padding(.top, 6)
                    .padding(.leading, 8)
                }

                if let error = validationError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }

                Divider()

                // Footer Actions
                HStack {
                    Button("Cancel") {
                        appState.cancelStreamConnectionTest()
                        persistDraftSettings()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isStartingBroadcast)

                    Spacer()

                    if isStartingBroadcast {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 4)
                        Text("Creating broadcast…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        startStream()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                            Text("Go Live")
                                .fontWeight(.semibold)
                        }
                        .padding(.horizontal, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isStartingBroadcast || (destinationMode == .youtubeOneClick && appState.activeProfile.youtubeChannel == nil))
                }
            }
            .padding(20)
        }
        .frame(minWidth: 590, idealWidth: 590, maxWidth: 590, minHeight: 540, idealHeight: 620, maxHeight: 740)
        .onAppear {
            loadFromProfile()
            if appState.autoStartSpeedTestInSetupSheet {
                appState.autoStartSpeedTestInSetupSheet = false
                appState.startStreamConnectionTest()
            }
        }
    }

    // MARK: - Subsections

    private var youtubeOneClickSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("YouTube Live (One-Click)")
                    .font(.headline)
                Spacer()
                if let channel = appState.activeProfile.youtubeChannel {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.green)
                        Text(channel.channelTitle)
                            .font(.caption.weight(.semibold))
                    }
                }
            }

            if appState.activeProfile.youtubeChannel == nil {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .foregroundStyle(Color.orange)
                    Text("Connect a YouTube channel to this Profile for zero-config One-Click streaming (or switch to RTMP / Custom).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Connect YouTube…") {
                        appState.openPreferences(tab: .youtube)
                        openWindow(id: CamSlammWindowID.preferences)
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else {
                HStack {
                    Text("Title:")
                        .frame(width: 90, alignment: .trailing)
                    TextField("Enter Live Broadcast Title", text: $youtubeLiveTitle)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: youtubeLiveTitle) { _, _ in validationError = nil }
                }

                HStack {
                    Text("Privacy:")
                        .frame(width: 90, alignment: .trailing)
                    Picker("Privacy", selection: $youtubeLivePrivacy) {
                        Text("Public").tag(YouTubePrivacyStatus.public)
                        Text("Unlisted").tag(YouTubePrivacyStatus.unlisted)
                        Text("Private").tag(YouTubePrivacyStatus.private)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 260)
                    Spacer()
                }

                HStack(alignment: .top) {
                    Text("Description:")
                        .frame(width: 90, alignment: .trailing)
                        .padding(.top, 4)
                    TextField("Optional broadcast description", text: $youtubeLiveDescription, axis: .vertical)
                        .lineLimit(2...3)
                        .textFieldStyle(.roundedBorder)
                }
            }
        }
    }

    private var customRTMPSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("RTMP / RTMPS Destination")
                .font(.headline)

            HStack {
                Text("Platform:")
                    .frame(width: 90, alignment: .trailing)
                Picker("Platform", selection: $platformPreset) {
                    ForEach(StreamPlatformPreset.allCases) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }
                .labelsHidden()
                .onChange(of: platformPreset) { _, newPreset in
                    if newPreset != .custom {
                        serverURL = newPreset.defaultServerURL
                    }
                    validationError = nil
                }
            }

            HStack {
                Text("Server URL:")
                    .frame(width: 90, alignment: .trailing)
                TextField("rtmps://a.rtmps.youtube.com/live2", text: $serverURL)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: serverURL) { _, _ in validationError = nil }
            }

            HStack(spacing: 6) {
                Text("Stream Key:")
                    .frame(width: 90, alignment: .trailing)
                Group {
                    if revealStreamKey {
                        TextField("Enter Stream Key Here", text: $streamKey)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        SecureField("Enter Stream Key Here", text: $streamKey)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .onChange(of: streamKey) { _, _ in validationError = nil }

                Button {
                    revealStreamKey.toggle()
                } label: {
                    Image(systemName: revealStreamKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.bordered)
                .help(revealStreamKey ? "Hide Stream Key" : "Show Stream Key")

                Button("Remove Key") {
                    streamKey = ""
                    appState.removeStreamKey()
                    validationError = nil
                }
                .buttonStyle(.bordered)
                .disabled(streamKey.isEmpty)
                .help("Clear the stream key and remove it from Keychain")
            }
        }
    }

    private var connectionSpeedTestSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Connection & Quality Check", systemImage: "speedometer")
                    .font(.headline)
                Spacer()
                if appState.isTestingStreamConnection {
                    Button("Cancel Test") {
                        appState.cancelStreamConnectionTest()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Test Connection") {
                        appState.startStreamConnectionTest()
                    }
                    .buttonStyle(.bordered)
                    .help("Run a 5–8 second upload bandwidth & jitter test (⌘⌥T)")
                }
            }

            if let progress = appState.streamSpeedTestProgress, appState.isTestingStreamConnection {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress.fractionCompleted)
                    HStack {
                        Text(progress.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let rtt = progress.measuredRTTMs {
                            Text("RTT \(Int(rtt.rounded())) ms")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            } else if let error = appState.streamSpeedTestError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else if let result = appState.streamSpeedTestResult {
                let badgeColor: Color = {
                    switch result.grade {
                    case .good: return Color.green
                    case .fair: return Color.orange
                    case .poor: return Color.red
                    }
                }()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(badgeColor)
                            .frame(width: 9, height: 9)
                        Text(result.summaryMessage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(badgeColor)
                        Spacer()
                        Button("Use Recommended") {
                            qualityPreset = result.recommendedQualityPreset
                            useCustomVideoBitrate = true
                            customVideoBitrateKbps = result.recommendedVideoBitrateKbps
                            appState.applyRecommendedSpeedTestSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    HStack(spacing: 14) {
                        Text(String(format: "Upload: %.1f Mbps", result.uploadMbps))
                        Text("RTT: \(Int(result.rttMs.rounded())) ms")
                        Text("Jitter: \(Int(result.jitterMs.rounded())) ms")
                        Text("Suggested: \(result.recommendedResolutionLabel)")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                    Text(result.detailMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(badgeColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text("Run a quick 5–8 second upload & jitter check to find the highest stable resolution and bitrate for your connection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Actions & Persistence

    private func loadFromProfile() {
        let cfg = appState.activeProfile.streamConfig
        // Default to One-Click YouTube when a YouTube channel is connected; otherwise honor saved mode or Custom RTMP
        if cfg.destinationMode == .youtubeOneClick && appState.activeProfile.youtubeChannel == nil && !appState.loadStreamKey().isEmpty {
            destinationMode = .customRTMP
        } else {
            destinationMode = cfg.destinationMode
        }
        youtubeLiveTitle = cfg.youtubeLiveTitle
        youtubeLiveDescription = cfg.youtubeLiveDescription
        youtubeLivePrivacy = cfg.youtubeLivePrivacy == .scheduled ? .unlisted : cfg.youtubeLivePrivacy

        platformPreset = cfg.platformPreset
        serverURL = cfg.serverURL.isEmpty ? cfg.platformPreset.defaultServerURL : cfg.serverURL
        qualityPreset = cfg.qualityPreset
        recordLocalCopy = cfg.recordLocalCopy
        if let custom = cfg.customVideoBitrateKbps {
            useCustomVideoBitrate = true
            customVideoBitrateKbps = custom
        } else {
            useCustomVideoBitrate = false
            customVideoBitrateKbps = cfg.qualityPreset.resolvedProfile(for: appState.effectiveOutputResolution).ceilingBitrateKbps
        }
        audioBitrateKbps = cfg.audioBitrateKbps
        streamKey = appState.loadStreamKey()
        validationError = nil
    }

    private func buildCurrentConfig() -> StreamConfig {
        StreamConfig(
            destinationMode: destinationMode,
            youtubeLiveTitle: youtubeLiveTitle,
            youtubeLiveDescription: youtubeLiveDescription,
            youtubeLivePrivacy: youtubeLivePrivacy,
            platformPreset: platformPreset,
            serverURL: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
            qualityPreset: qualityPreset,
            recordLocalCopy: recordLocalCopy,
            customVideoBitrateKbps: useCustomVideoBitrate ? max(800, min(25_000, customVideoBitrateKbps)) : nil,
            audioBitrateKbps: audioBitrateKbps
        )
    }

    private func persistDraftSettings() {
        appState.updateStreamConfig(buildCurrentConfig())
        let trimmed = streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            appState.saveStreamKey(trimmed)
        }
    }

    private func startStream() {
        let cfg = buildCurrentConfig()
        validationError = nil

        if destinationMode == .youtubeOneClick {
            isStartingBroadcast = true
            Task { @MainActor in
                defer { isStartingBroadcast = false }
                do {
                    let started = try await appState.startYouTubeOneClickLiveStream(config: cfg)
                    if started {
                        dismiss()
                    }
                } catch {
                    validationError = error.localizedDescription
                }
            }
        } else {
            do {
                let started = try appState.startLiveStream(config: cfg, streamKey: streamKey)
                if started {
                    dismiss()
                }
            } catch {
                validationError = error.localizedDescription
            }
        }
    }
}
