import SwiftUI

/// Simple, low-friction Go Live setup modal sheet backed by `Profile.streamConfig` and Keychain stream key storage.
public struct StreamSetupSheetView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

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
        VStack(alignment: .leading, spacing: 16) {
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

            Divider()

            // Destination
            VStack(alignment: .leading, spacing: 10) {
                Text("Destination")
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
                        .onChange(of: serverURL) { _, _ in
                            validationError = nil
                        }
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
                    .onChange(of: streamKey) { _, _ in
                        validationError = nil
                    }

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

            Divider()

            // Quality & Local Co-Recording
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
                HStack(spacing: 6) {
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

            // Footer actions
            HStack {
                Button("Cancel") {
                    persistDraftSettings()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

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
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            loadFromProfile()
        }
    }

    private func loadFromProfile() {
        let cfg = appState.activeProfile.streamConfig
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
