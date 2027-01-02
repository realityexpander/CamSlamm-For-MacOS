import Foundation
import CoreGraphics

// MARK: - Profile & Output Settings

public struct Profile: Identifiable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var resolution: VideoResolution
    public var codec: VideoCodec
    public var container: RecordingContainer
    public var scenes: [Scene]
    public var globalLayers: [VideoLayer] // "Show in All Scenes" overlays
    public var cameraEffects: [String: CameraEffectConfig] // Keyed by AVCaptureDevice.uniqueID
    public var microphoneEchoCancellation: [String: Bool] // Keyed by AVCaptureDevice.uniqueID
    public var outputFolderBookmark: Data?
    public var youtubeChannel: YouTubeChannelConfig?
    public var autoTranscribeAfterRecording: Bool
    public var autoGenerateThumbnailAfterTranscription: Bool
    public var preferredAIProvider: AIImageProvider?
    public var defaultCategoryID: String?
    public var defaultPrivacyStatus: YouTubePrivacyStatus?
    public var videoTitlePresets: [VideoTitlePreset]
    public var defaultVideoTitlePresetID: UUID?
    public var videoDescriptionPresets: [VideoDescriptionPreset]
    public var defaultVideoDescriptionPresetID: UUID?
    public var thumbnailPromptPresets: [ThumbnailPromptPreset]
    public var defaultThumbnailPresetID: UUID?
    public var videoTagsPresets: [VideoTagsPreset]
    public var defaultVideoTagsPresetID: UUID?
    public var sceneFolders: [SceneFolder]
    public var soundEffectFolders: [SoundEffectFolder]
    public var soundEffects: [SoundEffectItem]
    /// Per-AI-provider (`AIImageProvider.rawValue`) default Auto-Generate AI Thumbnail prompt scripts for future videos in this profile.
    public var autoThumbnailPrompts: [String: String]
    /// Per-profile live streaming settings (RTMP/RTMPS server URL, quality preset, local co-recording; stream key is stored in Keychain).
    public var streamConfig: StreamConfig

    public func isEchoCancellationEnabled(for deviceID: String) -> Bool {
        microphoneEchoCancellation[deviceID] ?? false
    }

    public var effectiveDefaultCategoryID: String {
        if let explicit = defaultCategoryID, !explicit.isEmpty {
            return explicit
        }
        if let channelCat = youtubeChannel?.defaultCategoryID, !channelCat.isEmpty {
            return channelCat
        }
        return "22"
    }

    public var effectiveDefaultPrivacyStatus: YouTubePrivacyStatus {
        if let explicit = defaultPrivacyStatus {
            return explicit
        }
        return youtubeChannel?.defaultPrivacyStatus ?? .private
    }

    public var effectiveDefaultVideoTitle: String {
        if let defaultID = defaultVideoTitlePresetID,
           let preset = videoTitlePresets.first(where: { $0.id == defaultID }) {
            return YouTubeTitleValidator.clamp(preset.titleText)
        }
        return ""
    }

    public var effectiveDefaultVideoDescription: String {
        if let defaultID = defaultVideoDescriptionPresetID,
           let preset = videoDescriptionPresets.first(where: { $0.id == defaultID }) {
            return preset.descriptionText
        }
        return youtubeChannel?.defaultDescriptionFooter ?? ""
    }

    public var effectiveDefaultVideoTags: [String] {
        if let defaultID = defaultVideoTagsPresetID,
           let preset = videoTagsPresets.first(where: { $0.id == defaultID }) {
            return preset.tags
        }
        return youtubeChannel?.defaultTags ?? []
    }

    public init(
        id: UUID = UUID(),
        name: String,
        resolution: VideoResolution = .fhd1080p60,
        codec: VideoCodec = .h264,
        container: RecordingContainer = .movFragmented,
        scenes: [Scene] = [],
        globalLayers: [VideoLayer] = [],
        cameraEffects: [String: CameraEffectConfig] = [:],
        microphoneEchoCancellation: [String: Bool] = [:],
        outputFolderBookmark: Data? = nil,
        youtubeChannel: YouTubeChannelConfig? = nil,
        autoTranscribeAfterRecording: Bool = false,
        autoGenerateThumbnailAfterTranscription: Bool = false,
        preferredAIProvider: AIImageProvider? = nil,
        defaultCategoryID: String? = nil,
        defaultPrivacyStatus: YouTubePrivacyStatus? = nil,
        videoTitlePresets: [VideoTitlePreset] = [],
        defaultVideoTitlePresetID: UUID? = nil,
        videoDescriptionPresets: [VideoDescriptionPreset] = [],
        defaultVideoDescriptionPresetID: UUID? = nil,
        thumbnailPromptPresets: [ThumbnailPromptPreset] = [],
        defaultThumbnailPresetID: UUID? = nil,
        videoTagsPresets: [VideoTagsPreset] = [],
        defaultVideoTagsPresetID: UUID? = nil,
        sceneFolders: [SceneFolder] = [],
        soundEffectFolders: [SoundEffectFolder] = [],
        soundEffects: [SoundEffectItem] = [],
        autoThumbnailPrompts: [String: String] = [:],
        streamConfig: StreamConfig = StreamConfig()
    ) {
        self.id = id
        self.name = name
        self.resolution = resolution
        self.codec = codec
        self.container = container
        self.scenes = scenes
        self.globalLayers = globalLayers
        self.cameraEffects = cameraEffects
        self.microphoneEchoCancellation = microphoneEchoCancellation
        self.outputFolderBookmark = outputFolderBookmark
        self.youtubeChannel = youtubeChannel
        self.autoTranscribeAfterRecording = autoTranscribeAfterRecording
        self.autoGenerateThumbnailAfterTranscription = autoGenerateThumbnailAfterTranscription
        self.preferredAIProvider = preferredAIProvider
        self.defaultCategoryID = defaultCategoryID ?? youtubeChannel?.defaultCategoryID ?? "22"
        self.defaultPrivacyStatus = defaultPrivacyStatus ?? youtubeChannel?.defaultPrivacyStatus
        self.videoTitlePresets = videoTitlePresets
        self.defaultVideoTitlePresetID = defaultVideoTitlePresetID
        self.videoDescriptionPresets = videoDescriptionPresets
        self.defaultVideoDescriptionPresetID = defaultVideoDescriptionPresetID
        self.thumbnailPromptPresets = thumbnailPromptPresets
        self.defaultThumbnailPresetID = defaultThumbnailPresetID
        self.videoTagsPresets = videoTagsPresets
        self.defaultVideoTagsPresetID = defaultVideoTagsPresetID
        self.sceneFolders = sceneFolders
        self.soundEffectFolders = soundEffectFolders
        self.soundEffects = soundEffects
        self.autoThumbnailPrompts = autoThumbnailPrompts
        self.streamConfig = streamConfig
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case resolution
        case codec
        case container
        case scenes
        case globalLayers
        case cameraEffects
        case microphoneEchoCancellation
        case outputFolderBookmark
        case youtubeChannel
        case autoTranscribeAfterRecording
        case autoGenerateThumbnailAfterTranscription
        case preferredAIProvider
        case defaultCategoryID
        case defaultPrivacyStatus
        case videoTitlePresets
        case defaultVideoTitlePresetID
        case videoDescriptionPresets
        case defaultVideoDescriptionPresetID
        case thumbnailPromptPresets
        case defaultThumbnailPresetID
        case videoTagsPresets
        case defaultVideoTagsPresetID
        case sceneFolders
        case soundEffectFolders
        case soundEffects
        case autoThumbnailPrompts
        case streamConfig
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        resolution = try c.decode(VideoResolution.self, forKey: .resolution)
        codec = try c.decode(VideoCodec.self, forKey: .codec)
        container = try c.decode(RecordingContainer.self, forKey: .container)
        scenes = try c.decode([Scene].self, forKey: .scenes)
        globalLayers = try c.decodeIfPresent([VideoLayer].self, forKey: .globalLayers) ?? []
        cameraEffects = try c.decodeIfPresent([String: CameraEffectConfig].self, forKey: .cameraEffects) ?? [:]
        microphoneEchoCancellation = try c.decodeIfPresent([String: Bool].self, forKey: .microphoneEchoCancellation) ?? [:]
        outputFolderBookmark = try c.decodeIfPresent(Data.self, forKey: .outputFolderBookmark)
        youtubeChannel = try c.decodeIfPresent(YouTubeChannelConfig.self, forKey: .youtubeChannel)
        autoTranscribeAfterRecording = try c.decodeIfPresent(Bool.self, forKey: .autoTranscribeAfterRecording) ?? false
        autoGenerateThumbnailAfterTranscription = try c.decodeIfPresent(Bool.self, forKey: .autoGenerateThumbnailAfterTranscription) ?? false
        preferredAIProvider = try c.decodeIfPresent(AIImageProvider.self, forKey: .preferredAIProvider)
        if c.contains(.defaultCategoryID) {
            defaultCategoryID = try c.decodeIfPresent(String.self, forKey: .defaultCategoryID)
        } else {
            defaultCategoryID = youtubeChannel?.defaultCategoryID ?? "22"
        }
        if c.contains(.defaultPrivacyStatus) {
            defaultPrivacyStatus = try c.decodeIfPresent(YouTubePrivacyStatus.self, forKey: .defaultPrivacyStatus)
        } else {
            defaultPrivacyStatus = youtubeChannel?.defaultPrivacyStatus
        }
        videoTitlePresets = try c.decodeIfPresent([VideoTitlePreset].self, forKey: .videoTitlePresets) ?? []
        defaultVideoTitlePresetID = try c.decodeIfPresent(UUID.self, forKey: .defaultVideoTitlePresetID)
        videoDescriptionPresets = try c.decodeIfPresent([VideoDescriptionPreset].self, forKey: .videoDescriptionPresets) ?? []
        defaultVideoDescriptionPresetID = try c.decodeIfPresent(UUID.self, forKey: .defaultVideoDescriptionPresetID)
        thumbnailPromptPresets = try c.decodeIfPresent([ThumbnailPromptPreset].self, forKey: .thumbnailPromptPresets) ?? []
        defaultThumbnailPresetID = try c.decodeIfPresent(UUID.self, forKey: .defaultThumbnailPresetID)
        videoTagsPresets = try c.decodeIfPresent([VideoTagsPreset].self, forKey: .videoTagsPresets) ?? []
        defaultVideoTagsPresetID = try c.decodeIfPresent(UUID.self, forKey: .defaultVideoTagsPresetID)
        sceneFolders = try c.decodeIfPresent([SceneFolder].self, forKey: .sceneFolders) ?? []
        soundEffectFolders = try c.decodeIfPresent([SoundEffectFolder].self, forKey: .soundEffectFolders) ?? []
        soundEffects = try c.decodeIfPresent([SoundEffectItem].self, forKey: .soundEffects) ?? []
        autoThumbnailPrompts = try c.decodeIfPresent([String: String].self, forKey: .autoThumbnailPrompts) ?? [:]
        streamConfig = try c.decodeIfPresent(StreamConfig.self, forKey: .streamConfig) ?? StreamConfig()
    }
}

public enum VideoResolution: String, Codable, CaseIterable, Sendable {
    case fhd1080p30 = "1080p30"
    case fhd1080p60 = "1080p60"
    case uhd4K30 = "4K30"
    case youtubeShort1080x1920p30 = "1080x1920p30"
    case youtubeShort1080x1920p60 = "1080x1920p60"

    public var titleDisplayString: String {
        switch self {
        case .fhd1080p30: return "1080p 30fps"
        case .fhd1080p60: return "1080p 60fps"
        case .uhd4K30: return "4K 30fps"
        case .youtubeShort1080x1920p30: return "1080×1920 30fps"
        case .youtubeShort1080x1920p60: return "1080×1920 60fps"
        }
    }
}

public enum VideoCodec: String, Codable, CaseIterable, Sendable {
    case h264 = "H.264"
    case hevc = "HEVC"
}

public enum RecordingContainer: String, Codable, CaseIterable, Sendable {
    case movFragmented = "mov"
    case mp4 = "mp4"
}

// MARK: - Scene, Preview & Audio Mix

public enum SceneSourceMode: String, Codable, CaseIterable, Sendable {
    case blank
    case camera
    case screenShare
    case videoFile
}

/// 1-level folder for organizing Scenes inside a Profile.
public struct SceneFolder: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isExpanded: Bool

    public init(id: UUID = UUID(), name: String, isExpanded: Bool = true) {
        self.id = id
        self.name = name
        self.isExpanded = isExpanded
    }
}

public enum SceneTransitionPhase: String, Codable, Hashable, Sendable {
    case `in`
    case out
}

public enum SceneTransitionKind: String, Codable, CaseIterable, Hashable, Sendable {
    case none
    case crossDissolve
    case fade
    case slideLeft
    case slideRight
    case slideUp
    case slideDown

    public func displayName(for phase: SceneTransitionPhase) -> String {
        switch self {
        case .none: return "None (Cut)"
        case .crossDissolve: return "Cross Dissolve"
        case .fade: return phase == .in ? "Fade In" : "Fade Out"
        case .slideLeft: return "Slide Left"
        case .slideRight: return "Slide Right"
        case .slideUp: return "Slide Up"
        case .slideDown: return "Slide Down"
        }
    }

    public var shortLabel: String {
        switch self {
        case .none: return "None"
        case .crossDissolve: return "Cross Dissolve"
        case .fade: return "Fade"
        case .slideLeft: return "Slide Left"
        case .slideRight: return "Slide Right"
        case .slideUp: return "Slide Up"
        case .slideDown: return "Slide Down"
        }
    }
}

public struct SceneTransitionConfig: Codable, Hashable, Sendable {
    public static let minDuration: TimeInterval = 0.0
    public static let maxDuration: TimeInterval = 60.0

    public var kind: SceneTransitionKind
    public var durationSeconds: TimeInterval

    public init(kind: SceneTransitionKind = .none, durationSeconds: TimeInterval = 0.5) {
        self.kind = kind
        self.durationSeconds = Self.clampedDuration(durationSeconds)
    }

    /// Raw initializer without 0.1s rounding (used for legacy programmatic cross-dissolve durations).
    public init(kind: SceneTransitionKind, exactDurationSeconds: TimeInterval) {
        self.kind = kind
        self.durationSeconds = exactDurationSeconds.isFinite
            ? max(Self.minDuration, min(Self.maxDuration, exactDurationSeconds))
            : 0.0
    }

    public static let none = SceneTransitionConfig(kind: .none, durationSeconds: 0.0)

    public var isActive: Bool {
        kind != .none && durationSeconds > 0.0001
    }

    public static func clampedDuration(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return 0.0 }
        let clamped = max(minDuration, min(maxDuration, seconds))
        return (clamped * 10.0).rounded() / 10.0
    }

    /// Formats duration in `SS.s` format (e.g. `0.5`, `10.5`, `60.0`).
    public static func formatDuration(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", clampedDuration(seconds))
    }

    /// Parses user-entered `SS.s` / `SS.ss` text into a clamped duration in `[0.0, 60.0]`.
    public static func parseDuration(_ raw: String) -> TimeInterval? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "s", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return clampedDuration(value)
    }

    /// Steps duration by `±0.1s` (or `±1.0s` when Shift is held), clamped to `0.0...60.0`.
    public static func stepDuration(_ current: TimeInterval, up: Bool, shiftHeld: Bool) -> TimeInterval {
        let delta = (shiftHeld ? 1.0 : 0.1) * (up ? 1.0 : -1.0)
        return clampedDuration(current + delta)
    }
}

public struct Scene: Identifiable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var isLocked: Bool
    /// `nil` = top-level scene; non-nil = inside a 1-level `SceneFolder`.
    public var folderID: UUID?
    /// Optional user-definable activation hotkey (defaults to `⌘⌥1` ... `⌘⌥9`, `⌘⌥0`).
    public var hotkey: SoundEffectHotkey?
    public var sourceMode: SceneSourceMode
    public var primaryCameraDeviceIDs: [String]
    public var primaryVideoBookmark: Data?
    public var layers: [VideoLayer]
    public var audioMix: [AudioSourceMixConfig]
    /// Designated primary microphone `AVCaptureDevice.uniqueID` (falls back to first enabled mic in `audioMix`).
    public var primaryMicrophoneDeviceID: String?
    public var includeSystemAudio: Bool
    public var systemAudioGain: Float
    public var inTransition: SceneTransitionConfig
    public var outTransition: SceneTransitionConfig
    /// Per-scene camera effect overrides keyed by `AVCaptureDevice.uniqueID` (falls back to `Profile.cameraEffects`).
    public var cameraEffects: [String: CameraEffectConfig]
    /// Opaque `#RRGGBB` fill color used when `sourceMode == .blank` (default `#000000`).
    public var blankColorHex: String

    public var effectivePrimaryMicrophoneID: String? {
        if let id = primaryMicrophoneDeviceID, audioMix.contains(where: { $0.id == id }) {
            return id
        }
        return audioMix.first?.id
    }

    public var isPrimaryMicrophoneMuted: Bool {
        guard let id = effectivePrimaryMicrophoneID,
              let cfg = audioMix.first(where: { $0.id == id }) else {
            return false
        }
        return cfg.isMuted
    }

    public var hasTransition: Bool {
        inTransition.isActive || outTransition.isActive
    }

    public init(
        id: UUID = UUID(),
        name: String,
        isLocked: Bool = false,
        folderID: UUID? = nil,
        hotkey: SoundEffectHotkey? = nil,
        sourceMode: SceneSourceMode = .camera,
        primaryCameraDeviceIDs: [String] = [],
        primaryVideoBookmark: Data? = nil,
        layers: [VideoLayer] = [],
        audioMix: [AudioSourceMixConfig] = [],
        primaryMicrophoneDeviceID: String? = nil,
        includeSystemAudio: Bool = false,
        systemAudioGain: Float = 1.0,
        inTransition: SceneTransitionConfig = .none,
        outTransition: SceneTransitionConfig = .none,
        cameraEffects: [String: CameraEffectConfig] = [:],
        blankColorHex: String = "#000000"
    ) {
        self.id = id
        self.name = name
        self.isLocked = isLocked
        self.folderID = folderID
        self.hotkey = hotkey
        self.sourceMode = sourceMode
        self.primaryCameraDeviceIDs = primaryCameraDeviceIDs
        self.primaryVideoBookmark = primaryVideoBookmark
        self.layers = layers
        self.audioMix = audioMix
        self.primaryMicrophoneDeviceID = primaryMicrophoneDeviceID
        self.includeSystemAudio = includeSystemAudio
        self.systemAudioGain = systemAudioGain
        self.inTransition = inTransition
        self.outTransition = outTransition
        self.cameraEffects = cameraEffects
        self.blankColorHex = blankColorHex
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, isLocked, folderID, hotkey, sourceMode
        case primaryCameraDeviceIDs, primaryVideoBookmark, layers
        case audioMix, primaryMicrophoneDeviceID, includeSystemAudio, systemAudioGain
        case inTransition, outTransition, cameraEffects, blankColorHex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isLocked = try c.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
        folderID = try c.decodeIfPresent(UUID.self, forKey: .folderID) ?? nil
        hotkey = try c.decodeIfPresent(SoundEffectHotkey.self, forKey: .hotkey)
        sourceMode = try c.decode(SceneSourceMode.self, forKey: .sourceMode)
        primaryCameraDeviceIDs = try c.decodeIfPresent([String].self, forKey: .primaryCameraDeviceIDs) ?? []
        primaryVideoBookmark = try c.decodeIfPresent(Data.self, forKey: .primaryVideoBookmark)
        layers = try c.decodeIfPresent([VideoLayer].self, forKey: .layers) ?? []
        audioMix = try c.decodeIfPresent([AudioSourceMixConfig].self, forKey: .audioMix) ?? []
        primaryMicrophoneDeviceID = try c.decodeIfPresent(String.self, forKey: .primaryMicrophoneDeviceID)
        includeSystemAudio = try c.decodeIfPresent(Bool.self, forKey: .includeSystemAudio) ?? false
        systemAudioGain = try c.decodeIfPresent(Float.self, forKey: .systemAudioGain) ?? 1.0
        inTransition = try c.decodeIfPresent(SceneTransitionConfig.self, forKey: .inTransition) ?? .none
        outTransition = try c.decodeIfPresent(SceneTransitionConfig.self, forKey: .outTransition) ?? .none
        cameraEffects = try c.decodeIfPresent([String: CameraEffectConfig].self, forKey: .cameraEffects) ?? [:]
        blankColorHex = try c.decodeIfPresent(String.self, forKey: .blankColorHex) ?? "#000000"
    }
}

public struct AudioSourceMixConfig: Identifiable, Codable, Hashable, Sendable {
    public var id: String // AVCaptureDevice.uniqueID
    public var gain: Float
    public var isMuted: Bool

    public init(id: String, gain: Float = 1.0, isMuted: Bool = false) {
        self.id = id
        self.gain = gain
        self.isMuted = isMuted
    }
}

public enum ChromaKeyMode: String, Codable, CaseIterable, Hashable, Sendable {
    case transparent
    case blurBackground

    public var displayName: String {
        switch self {
        case .transparent: return "Transparent"
        case .blurBackground: return "Blur Background"
        }
    }
}

/// Shared Green Screen / Chroma Key configuration used by both Camera inputs (`CameraEffectConfig`)
/// and Compositing layers (`VideoLayer`: Camera, Movie, GIF, Static Image, Desktop).
public struct ChromaKeyConfig: Codable, Hashable, Sendable {
    public static let defaultGreenHex = "#00B140"
    public static let defaultBlueHex = "#0047BB"

    public var isEnabled: Bool
    public var mode: ChromaKeyMode
    /// Opaque RGB hex color (`#RRGGBB`, alpha disallowed).
    public var keyColorHex: String
    /// Cutoff / sensitivity (`0 ... 100`).
    public var fadeLevel: CGFloat
    /// Edge feathering / softness (`0 ... 100`).
    public var smoothness: CGFloat
    /// Color spill desaturation on foreground edges (`0 ... 100`).
    public var spillSuppression: CGFloat
    /// Background Gaussian blur strength (`0 ... 100`) when `mode == .blurBackground`.
    public var blurAmount: CGFloat
    /// When enabled, caps output resolution & frame rate to 1080p30 while Green Screen is active.
    public var capOutputTo1080p30: Bool

    public init(
        isEnabled: Bool = false,
        mode: ChromaKeyMode = .transparent,
        keyColorHex: String = ChromaKeyConfig.defaultGreenHex,
        fadeLevel: CGFloat = 38.0,
        smoothness: CGFloat = 15.0,
        spillSuppression: CGFloat = 35.0,
        blurAmount: CGFloat = 45.0,
        capOutputTo1080p30: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.mode = mode
        self.keyColorHex = Self.sanitizedOpaqueHex(keyColorHex)
        self.fadeLevel = max(0, min(100, fadeLevel))
        self.smoothness = max(0, min(100, smoothness))
        self.spillSuppression = max(0, min(100, spillSuppression))
        self.blurAmount = max(0, min(100, blurAmount))
        self.capOutputTo1080p30 = capOutputTo1080p30
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, mode, keyColorHex, fadeLevel, smoothness
        case spillSuppression, blurAmount, capOutputTo1080p30
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        mode = try c.decodeIfPresent(ChromaKeyMode.self, forKey: .mode) ?? .transparent
        let rawHex = try c.decodeIfPresent(String.self, forKey: .keyColorHex) ?? Self.defaultGreenHex
        keyColorHex = Self.sanitizedOpaqueHex(rawHex)
        fadeLevel = max(0, min(100, try c.decodeIfPresent(CGFloat.self, forKey: .fadeLevel) ?? 38.0))
        smoothness = max(0, min(100, try c.decodeIfPresent(CGFloat.self, forKey: .smoothness) ?? 15.0))
        spillSuppression = max(0, min(100, try c.decodeIfPresent(CGFloat.self, forKey: .spillSuppression) ?? 35.0))
        blurAmount = max(0, min(100, try c.decodeIfPresent(CGFloat.self, forKey: .blurAmount) ?? 45.0))
        capOutputTo1080p30 = try c.decodeIfPresent(Bool.self, forKey: .capOutputTo1080p30) ?? true
    }

    /// Strips any alpha channel so chroma key colors are always opaque `#RRGGBB`.
    public static func sanitizedOpaqueHex(_ hex: String) -> String {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        if cleaned.count == 6, UInt64(cleaned, radix: 16) != nil {
            return "#\(cleaned)"
        }
        if cleaned.count == 8, UInt64(cleaned, radix: 16) != nil {
            return "#\(cleaned.prefix(6))"
        }
        return defaultGreenHex
    }

    public mutating func resetParameters() {
        mode = .transparent
        keyColorHex = Self.defaultGreenHex
        fadeLevel = 38.0
        smoothness = 15.0
        spillSuppression = 35.0
        blurAmount = 45.0
        capOutputTo1080p30 = true
    }
}

public struct CameraEffectConfig: Codable, Hashable, Sendable {
    public var isDigitalZoomEnabled: Bool
    public var zoom: CGFloat
    public var panX: CGFloat
    public var panY: CGFloat
    public var cropTop: CGFloat
    public var cropBottom: CGFloat
    public var cropLeft: CGFloat
    public var cropRight: CGFloat
    public var isMirrored: Bool
    /// Picture Settings (`-100 ... 100`, `0` = neutral).
    public var brightness: CGFloat
    public var temperature: CGFloat
    public var tint: CGFloat
    public var saturation: CGFloat
    public var gamma: CGFloat
    /// Stylistic effects & 90° orientation.
    public var isBlackAndWhite: Bool
    public var isSepiaTone: Bool
    public var isBlurEnabled: Bool
    /// Blur amount (`0 ... 100`).
    public var blurAmount: CGFloat
    /// Clockwise 90° turns (`0`, `1`, `2`, `3` → `0°`, `90°`, `180°`, `270°`).
    public var rotationQuarterTurns: Int
    /// Green Screen / Chroma Key settings for this camera input.
    public var chromaKey: ChromaKeyConfig

    public var rotationDegrees: Int {
        (((rotationQuarterTurns % 4) + 4) % 4) * 90
    }

    public init(
        isDigitalZoomEnabled: Bool = false,
        zoom: CGFloat = 1.0,
        panX: CGFloat = 0.0,
        panY: CGFloat = 0.0,
        cropTop: CGFloat = 0.0,
        cropBottom: CGFloat = 0.0,
        cropLeft: CGFloat = 0.0,
        cropRight: CGFloat = 0.0,
        isMirrored: Bool = false,
        brightness: CGFloat = 0.0,
        temperature: CGFloat = 0.0,
        tint: CGFloat = 0.0,
        saturation: CGFloat = 0.0,
        gamma: CGFloat = 0.0,
        isBlackAndWhite: Bool = false,
        isSepiaTone: Bool = false,
        isBlurEnabled: Bool = false,
        blurAmount: CGFloat = 20.0,
        rotationQuarterTurns: Int = 0,
        chromaKey: ChromaKeyConfig = ChromaKeyConfig()
    ) {
        self.isDigitalZoomEnabled = isDigitalZoomEnabled
        self.zoom = zoom
        self.panX = panX
        self.panY = panY
        self.cropTop = cropTop
        self.cropBottom = cropBottom
        self.cropLeft = cropLeft
        self.cropRight = cropRight
        self.isMirrored = isMirrored
        self.brightness = brightness
        self.temperature = temperature
        self.tint = tint
        self.saturation = saturation
        self.gamma = gamma
        self.isBlackAndWhite = isBlackAndWhite
        self.isSepiaTone = isSepiaTone
        self.isBlurEnabled = isBlurEnabled
        self.blurAmount = blurAmount
        self.rotationQuarterTurns = ((rotationQuarterTurns % 4) + 4) % 4
        self.chromaKey = chromaKey
    }

    private enum CodingKeys: String, CodingKey {
        case isDigitalZoomEnabled, zoom, panX, panY
        case cropTop, cropBottom, cropLeft, cropRight, isMirrored
        case brightness, temperature, tint, saturation, gamma
        case isBlackAndWhite, isSepiaTone, isBlurEnabled, blurAmount
        case rotationQuarterTurns, chromaKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedZoom = try c.decodeIfPresent(CGFloat.self, forKey: .zoom) ?? 1.0
        zoom = decodedZoom
        isDigitalZoomEnabled = try c.decodeIfPresent(Bool.self, forKey: .isDigitalZoomEnabled) ?? (decodedZoom > 1.001)
        panX = try c.decodeIfPresent(CGFloat.self, forKey: .panX) ?? 0.0
        panY = try c.decodeIfPresent(CGFloat.self, forKey: .panY) ?? 0.0
        cropTop = try c.decodeIfPresent(CGFloat.self, forKey: .cropTop) ?? 0.0
        cropBottom = try c.decodeIfPresent(CGFloat.self, forKey: .cropBottom) ?? 0.0
        cropLeft = try c.decodeIfPresent(CGFloat.self, forKey: .cropLeft) ?? 0.0
        cropRight = try c.decodeIfPresent(CGFloat.self, forKey: .cropRight) ?? 0.0
        isMirrored = try c.decodeIfPresent(Bool.self, forKey: .isMirrored) ?? false
        brightness = try c.decodeIfPresent(CGFloat.self, forKey: .brightness) ?? 0.0
        temperature = try c.decodeIfPresent(CGFloat.self, forKey: .temperature) ?? 0.0
        tint = try c.decodeIfPresent(CGFloat.self, forKey: .tint) ?? 0.0
        saturation = try c.decodeIfPresent(CGFloat.self, forKey: .saturation) ?? 0.0
        gamma = try c.decodeIfPresent(CGFloat.self, forKey: .gamma) ?? 0.0
        isBlackAndWhite = try c.decodeIfPresent(Bool.self, forKey: .isBlackAndWhite) ?? false
        isSepiaTone = try c.decodeIfPresent(Bool.self, forKey: .isSepiaTone) ?? false
        isBlurEnabled = try c.decodeIfPresent(Bool.self, forKey: .isBlurEnabled) ?? false
        blurAmount = try c.decodeIfPresent(CGFloat.self, forKey: .blurAmount) ?? 20.0
        let rawTurns = try c.decodeIfPresent(Int.self, forKey: .rotationQuarterTurns) ?? 0
        rotationQuarterTurns = ((rawTurns % 4) + 4) % 4
        chromaKey = try c.decodeIfPresent(ChromaKeyConfig.self, forKey: .chromaKey) ?? ChromaKeyConfig()
    }

    public mutating func resetDigitalZoom() {
        zoom = 1.0
        panX = 0.0
        panY = 0.0
    }

    public mutating func resetPictureSettings() {
        brightness = 0.0
        temperature = 0.0
        tint = 0.0
        saturation = 0.0
        gamma = 0.0
    }

    public mutating func rotate90Degrees() {
        rotationQuarterTurns = (rotationQuarterTurns + 1) % 4
    }
}

// MARK: - Layers, Styling & Transitions

/// Non-destructive normalized crop insets (`0.0 ... 0.95`) relative to a `VideoLayer`'s uncropped `frame`.
/// `left + right` and `top + bottom` are clamped to `<= 1.0 - minVisibleFraction` (`0.95`).
public struct LayerCropInsets: Codable, Hashable, Sendable {
    public static let minVisibleFraction: CGFloat = 0.05
    public static let maxSingleInset: CGFloat = 1.0 - minVisibleFraction
    public static let zero = LayerCropInsets()

    public var top: CGFloat
    public var left: CGFloat
    public var right: CGFloat
    public var bottom: CGFloat

    public init(
        top: CGFloat = 0,
        left: CGFloat = 0,
        right: CGFloat = 0,
        bottom: CGFloat = 0
    ) {
        self.top = top
        self.left = left
        self.right = right
        self.bottom = bottom
    }

    public var isZero: Bool {
        top <= 0.0001 && left <= 0.0001 && right <= 0.0001 && bottom <= 0.0001
    }

    /// Returns a copy with all four insets clamped within `[0, 0.95]` and remaining width/height `>= 0.05`.
    public func clamped() -> LayerCropInsets {
        var t = max(0, min(Self.maxSingleInset, top.isFinite ? top : 0))
        var b = max(0, min(Self.maxSingleInset, bottom.isFinite ? bottom : 0))
        var l = max(0, min(Self.maxSingleInset, left.isFinite ? left : 0))
        var r = max(0, min(Self.maxSingleInset, right.isFinite ? right : 0))

        let maxSum = Self.maxSingleInset
        if t + b > maxSum {
            let overflow = (t + b) - maxSum
            b = max(0, b - overflow)
            if t + b > maxSum {
                t = max(0, maxSum - b)
            }
        }
        if l + r > maxSum {
            let overflow = (l + r) - maxSum
            r = max(0, r - overflow)
            if l + r > maxSum {
                l = max(0, maxSum - r)
            }
        }
        return LayerCropInsets(top: t, left: l, right: r, bottom: b)
    }

    /// Visible sub-rect in normalized top-left coordinates (`0...1`) relative to the layer's full uncropped `frame`.
    public var normalizedVisibleRect: CGRect {
        let c = clamped()
        return CGRect(
            x: c.left,
            y: c.top,
            width: max(Self.minVisibleFraction, 1.0 - c.left - c.right),
            height: max(Self.minVisibleFraction, 1.0 - c.top - c.bottom)
        )
    }

    /// Visible rect in normalized canvas coordinates (`0...1`, top-left origin) for a given uncropped layer `frame`.
    public func visibleCanvasFrame(for uncroppedFrame: CGRect) -> CGRect {
        let c = clamped()
        let x = uncroppedFrame.minX + uncroppedFrame.width * c.left
        let y = uncroppedFrame.minY + uncroppedFrame.height * c.top
        let w = uncroppedFrame.width * max(Self.minVisibleFraction, 1.0 - c.left - c.right)
        let h = uncroppedFrame.height * max(Self.minVisibleFraction, 1.0 - c.top - c.bottom)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// Integer pixel representation of either a layer's canvas bounds (Size) or crop box (Crop).
public struct LayerPixelBox: Equatable, Sendable {
    public var top: Int
    public var left: Int
    public var right: Int
    public var bottom: Int
    public var width: Int
    public var height: Int

    public init(top: Int, left: Int, right: Int, bottom: Int, width: Int, height: Int) {
        self.top = top
        self.left = left
        self.right = right
        self.bottom = bottom
        self.width = width
        self.height = height
    }
}

/// Pixel-space conversion and clamping helpers for the Inspect Panel inline X/Y/W/H editors
/// and the live numeric `Crop...` and `Size...` dialogs.
public enum LayerGeometryMath {
    public static let minNormalizedSize: CGFloat = 0.05
    public static let maxCanvasExtentMultiplier: Int = 4

    // MARK: - Size & Position (canvas pixels)

    public static func sizePixels(for frame: CGRect, canvasSize: CGSize) -> LayerPixelBox {
        let cw = max(1, Int(canvasSize.width.rounded()))
        let ch = max(1, Int(canvasSize.height.rounded()))
        let left = Int((frame.minX * CGFloat(cw)).rounded())
        let top = Int((frame.minY * CGFloat(ch)).rounded())
        let width = max(1, Int((frame.width * CGFloat(cw)).rounded()))
        let height = max(1, Int((frame.height * CGFloat(ch)).rounded()))
        let right = left + width
        let bottom = top + height
        return LayerPixelBox(top: top, left: left, right: right, bottom: bottom, width: width, height: height)
    }

    public static func frame(
        fromSizeX x: Int,
        y: Int,
        width: Int,
        height: Int,
        canvasSize: CGSize
    ) -> CGRect {
        let cw = max(1, Int(canvasSize.width.rounded()))
        let ch = max(1, Int(canvasSize.height.rounded()))
        let minW = max(1, Int((CGFloat(cw) * minNormalizedSize).rounded()))
        let minH = max(1, Int((CGFloat(ch) * minNormalizedSize).rounded()))
        let maxW = cw * maxCanvasExtentMultiplier
        let maxH = ch * maxCanvasExtentMultiplier
        let minX = -cw * maxCanvasExtentMultiplier
        let maxX = cw * maxCanvasExtentMultiplier
        let minY = -ch * maxCanvasExtentMultiplier
        let maxY = ch * maxCanvasExtentMultiplier

        let clampedW = max(minW, min(maxW, width))
        let clampedH = max(minH, min(maxH, height))
        let clampedX = max(minX, min(maxX, x))
        let clampedY = max(minY, min(maxY, y))

        return CGRect(
            x: CGFloat(clampedX) / CGFloat(cw),
            y: CGFloat(clampedY) / CGFloat(ch),
            width: CGFloat(clampedW) / CGFloat(cw),
            height: CGFloat(clampedH) / CGFloat(ch)
        )
    }

    /// Translates the layer's top-left corner to `(x, y)` in canvas pixels while preserving its width and height.
    /// Allows negative and off-canvas coordinates.
    public static func translatingLocation(
        frame current: CGRect,
        canvasSize: CGSize,
        x: Int? = nil,
        y: Int? = nil
    ) -> CGRect {
        let box = sizePixels(for: current, canvasSize: canvasSize)
        let newX = x ?? box.left
        let newY = y ?? box.top
        return frame(fromSizeX: newX, y: newY, width: box.width, height: box.height, canvasSize: canvasSize)
    }

    /// Nudges the layer's top-left corner by `(dxPixels, dyPixels)` while preserving its width and height.
    public static func nudgingLocation(
        frame current: CGRect,
        canvasSize: CGSize,
        dxPixels: Int,
        dyPixels: Int
    ) -> CGRect {
        let box = sizePixels(for: current, canvasSize: canvasSize)
        return translatingLocation(
            frame: current,
            canvasSize: canvasSize,
            x: box.left + dxPixels,
            y: box.top + dyPixels
        )
    }

    /// Centers the layer in the middle of the recordable canvas while preserving its current width and height.
    public static func centeringFrame(frame current: CGRect) -> CGRect {
        CGRect(
            x: 0.5 - current.width * 0.5,
            y: 0.5 - current.height * 0.5,
            width: current.width,
            height: current.height
        )
    }

    public static func updatingSize(
        frame current: CGRect,
        canvasSize: CGSize,
        top: Int? = nil,
        left: Int? = nil,
        right: Int? = nil,
        bottom: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        lockAspectRatio: Bool = false,
        aspectRatio: CGFloat? = nil
    ) -> CGRect {
        let cw = max(1, Int(canvasSize.width.rounded()))
        let ch = max(1, Int(canvasSize.height.rounded()))
        let minW = max(1, Int((CGFloat(cw) * minNormalizedSize).rounded()))
        let minH = max(1, Int((CGFloat(ch) * minNormalizedSize).rounded()))
        let maxW = cw * maxCanvasExtentMultiplier
        let maxH = ch * maxCanvasExtentMultiplier
        let box = sizePixels(for: current, canvasSize: canvasSize)
        let ratio = max(0.05, aspectRatio ?? (CGFloat(box.width) / CGFloat(max(1, box.height))))

        var newLeft = box.left
        var newTop = box.top
        var newWidth = box.width
        var newHeight = box.height

        if let l = left {
            let fixedRight = box.right
            var candidateW = max(minW, min(maxW, fixedRight - l))
            if lockAspectRatio {
                var candidateH = Int((CGFloat(candidateW) / ratio).rounded())
                if candidateH < minH {
                    candidateH = minH
                    candidateW = max(minW, min(maxW, Int((CGFloat(candidateH) * ratio).rounded())))
                } else if candidateH > maxH {
                    candidateH = maxH
                    candidateW = max(minW, min(maxW, Int((CGFloat(candidateH) * ratio).rounded())))
                }
                newHeight = candidateH
            }
            newWidth = candidateW
            newLeft = fixedRight - newWidth
        }
        if let t = top {
            let fixedBottom = box.bottom
            var candidateH = max(minH, min(maxH, fixedBottom - t))
            if lockAspectRatio {
                var candidateW = Int((CGFloat(candidateH) * ratio).rounded())
                if candidateW < minW {
                    candidateW = minW
                    candidateH = max(minH, min(maxH, Int((CGFloat(candidateW) / ratio).rounded())))
                } else if candidateW > maxW {
                    candidateW = maxW
                    candidateH = max(minH, min(maxH, Int((CGFloat(candidateW) / ratio).rounded())))
                }
                newWidth = candidateW
            }
            newHeight = candidateH
            newTop = fixedBottom - newHeight
        }
        if let r = right {
            var candidateW = max(minW, min(maxW, r - newLeft))
            if lockAspectRatio {
                var candidateH = Int((CGFloat(candidateW) / ratio).rounded())
                if candidateH < minH {
                    candidateH = minH
                    candidateW = max(minW, min(maxW, Int((CGFloat(candidateH) * ratio).rounded())))
                } else if candidateH > maxH {
                    candidateH = maxH
                    candidateW = max(minW, min(maxW, Int((CGFloat(candidateH) * ratio).rounded())))
                }
                newHeight = candidateH
            }
            newWidth = candidateW
        }
        if let b = bottom {
            var candidateH = max(minH, min(maxH, b - newTop))
            if lockAspectRatio {
                var candidateW = Int((CGFloat(candidateH) * ratio).rounded())
                if candidateW < minW {
                    candidateW = minW
                    candidateH = max(minH, min(maxH, Int((CGFloat(candidateW) / ratio).rounded())))
                } else if candidateW > maxW {
                    candidateW = maxW
                    candidateH = max(minH, min(maxH, Int((CGFloat(candidateW) / ratio).rounded())))
                }
                newWidth = candidateW
            }
            newHeight = candidateH
        }
        if let w = width {
            var candidateW = max(minW, min(maxW, w))
            if lockAspectRatio {
                var candidateH = Int((CGFloat(candidateW) / ratio).rounded())
                if candidateH < minH {
                    candidateH = minH
                    candidateW = max(minW, min(maxW, Int((CGFloat(candidateH) * ratio).rounded())))
                } else if candidateH > maxH {
                    candidateH = maxH
                    candidateW = max(minW, min(maxW, Int((CGFloat(candidateH) * ratio).rounded())))
                }
                newHeight = candidateH
            }
            newWidth = candidateW
        }
        if let h = height {
            var candidateH = max(minH, min(maxH, h))
            if lockAspectRatio {
                var candidateW = Int((CGFloat(candidateH) * ratio).rounded())
                if candidateW < minW {
                    candidateW = minW
                    candidateH = max(minH, min(maxH, Int((CGFloat(candidateW) / ratio).rounded())))
                } else if candidateW > maxW {
                    candidateW = maxW
                    candidateH = max(minH, min(maxH, Int((CGFloat(candidateW) / ratio).rounded())))
                }
                newWidth = candidateW
            }
            newHeight = candidateH
        }

        return frame(fromSizeX: newLeft, y: newTop, width: newWidth, height: newHeight, canvasSize: canvasSize)
    }

    // MARK: - Crop (layer pixels)

    public static func layerPixelSize(for frame: CGRect, canvasSize: CGSize) -> (width: Int, height: Int) {
        let lw = max(1, Int((frame.width * max(1, canvasSize.width)).rounded()))
        let lh = max(1, Int((frame.height * max(1, canvasSize.height)).rounded()))
        return (lw, lh)
    }

    /// Returns pixel crop metrics relative to the layer's full uncropped pixel dimensions:
    /// `top`, `left`, `right`, `bottom` are inset pixels trimmed from each edge;
    /// `width` and `height` are the remaining visible cropped dimensions in pixels.
    public static func cropPixels(
        for crop: LayerCropInsets,
        frame: CGRect,
        canvasSize: CGSize
    ) -> LayerPixelBox {
        let (lw, lh) = layerPixelSize(for: frame, canvasSize: canvasSize)
        let c = crop.clamped()
        let left = max(0, min(lw - 1, Int((c.left * CGFloat(lw)).rounded())))
        let right = max(0, min(lw - 1 - left, Int((c.right * CGFloat(lw)).rounded())))
        let top = max(0, min(lh - 1, Int((c.top * CGFloat(lh)).rounded())))
        let bottom = max(0, min(lh - 1 - top, Int((c.bottom * CGFloat(lh)).rounded())))
        let visibleW = max(1, lw - left - right)
        let visibleH = max(1, lh - top - bottom)
        return LayerPixelBox(top: top, left: left, right: right, bottom: bottom, width: visibleW, height: visibleH)
    }

    public static func updatingCrop(
        crop current: LayerCropInsets,
        frame: CGRect,
        canvasSize: CGSize,
        top: Int? = nil,
        left: Int? = nil,
        right: Int? = nil,
        bottom: Int? = nil,
        width: Int? = nil,
        height: Int? = nil
    ) -> LayerCropInsets {
        let (lw, lh) = layerPixelSize(for: frame, canvasSize: canvasSize)
        let minVisibleW = max(1, Int((CGFloat(lw) * LayerCropInsets.minVisibleFraction).rounded(.up)))
        let minVisibleH = max(1, Int((CGFloat(lh) * LayerCropInsets.minVisibleFraction).rounded(.up)))
        let box = cropPixels(for: current, frame: frame, canvasSize: canvasSize)

        var newTop = box.top
        var newLeft = box.left
        var newRight = box.right
        var newBottom = box.bottom

        if let t = top {
            newTop = max(0, min(lh - minVisibleH - newBottom, t))
        }
        if let b = bottom {
            newBottom = max(0, min(lh - minVisibleH - newTop, b))
        }
        if let l = left {
            newLeft = max(0, min(lw - minVisibleW - newRight, l))
        }
        if let r = right {
            newRight = max(0, min(lw - minVisibleW - newLeft, r))
        }
        if let w = width {
            let clampedW = max(minVisibleW, min(lw, w))
            let proposedRight = lw - newLeft - clampedW
            if proposedRight >= 0 {
                newRight = proposedRight
            } else {
                newRight = 0
                newLeft = max(0, lw - clampedW)
            }
        }
        if let h = height {
            let clampedH = max(minVisibleH, min(lh, h))
            let proposedBottom = lh - newTop - clampedH
            if proposedBottom >= 0 {
                newBottom = proposedBottom
            } else {
                newBottom = 0
                newTop = max(0, lh - clampedH)
            }
        }

        return LayerCropInsets(
            top: CGFloat(newTop) / CGFloat(lh),
            left: CGFloat(newLeft) / CGFloat(lw),
            right: CGFloat(newRight) / CGFloat(lw),
            bottom: CGFloat(newBottom) / CGFloat(lh)
        ).clamped()
    }
}

public enum LayerShapeKind: String, Codable, CaseIterable, Hashable, Sendable {
    case rectangle
    case circle
}

public struct LayerDropShadowConfig: Codable, Equatable, Hashable, Sendable {
    public var isEnabled: Bool
    public var colorHex: String
    /// Angle in degrees (`0...360`; `45°` = down-right, `90°` = down).
    public var angle: Double
    /// Blur radius in pixels (`0...100`).
    public var blurRadius: Double
    /// Offset distance in pixels (`0...100`).
    public var offset: Double
    /// Intensity percentage (`0...200`).
    public var intensity: Double

    public init(
        isEnabled: Bool = false,
        colorHex: String = "#000000",
        angle: Double = 45.0,
        blurRadius: Double = 14.0,
        offset: Double = 8.0,
        intensity: Double = 75.0
    ) {
        self.isEnabled = isEnabled
        self.colorHex = colorHex
        self.angle = angle
        self.blurRadius = blurRadius
        self.offset = offset
        self.intensity = intensity
    }
}

public struct VideoLayer: Identifiable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var sourceType: SourceType
    public var frame: CGRect // Normalized (0.0 ... 1.0)
    public var cropInsets: LayerCropInsets
    public var zIndex: Int
    public var isVisible: Bool
    public var isLocked: Bool
    public var opacity: CGFloat
    public var cornerRadius: CGFloat
    public var rotationDegrees: CGFloat
    public var borderWidth: CGFloat
    public var borderColorHex: String?
    public var enterTransition: LayerTransition
    public var exitTransition: LayerTransition
    /// Optional user-definable hotkey (visibility toggle, or playback control for Movies/GIFs).
    public var hotkey: SoundEffectHotkey?
    /// Shape geometry for `.shape` layers (`.rectangle` by default for backward compatibility).
    public var shapeKind: LayerShapeKind
    /// Per-layer Green Screen / Chroma Key settings (Camera, Movie, GIF, Static Image, Desktop).
    public var chromaKey: ChromaKeyConfig
    /// Per-layer Drop Shadow settings (all non-text composite layers; text layers use TextOverlayStyle drop shadow).
    public var dropShadow: LayerDropShadowConfig
    /// Per-layer interactive & lifecycle action rule (UUID-linked to target layers/scenes).
    public var actionConfig: LayerActionConfig
    /// Portable filename (e.g. "logo.png", "intro.mp4") used to auto-relink shared scenes on another Mac or show missing-media messages.
    public var originalFileName: String?
    /// Optional 1-level relative subfolder inside a shared scene folder (e.g. "Media").
    public var relativeSubfolder: String?

    public init(
        id: UUID = UUID(),
        name: String = "Layer",
        sourceType: SourceType,
        frame: CGRect = CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3),
        cropInsets: LayerCropInsets = .zero,
        zIndex: Int = 0,
        isVisible: Bool = true,
        isLocked: Bool = false,
        opacity: CGFloat = 1.0,
        cornerRadius: CGFloat = 0.0,
        rotationDegrees: CGFloat = 0.0,
        borderWidth: CGFloat = 0.0,
        borderColorHex: String? = nil,
        enterTransition: LayerTransition = .fade(duration: 0.25, easing: .easeOut),
        exitTransition: LayerTransition = .fade(duration: 0.25, easing: .easeIn),
        hotkey: SoundEffectHotkey? = nil,
        shapeKind: LayerShapeKind = .rectangle,
        chromaKey: ChromaKeyConfig = ChromaKeyConfig(),
        dropShadow: LayerDropShadowConfig = LayerDropShadowConfig(),
        actionConfig: LayerActionConfig = LayerActionConfig(),
        originalFileName: String? = nil,
        relativeSubfolder: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sourceType = sourceType
        self.frame = frame
        self.cropInsets = cropInsets.clamped()
        self.zIndex = zIndex
        self.isVisible = isVisible
        self.isLocked = isLocked
        self.opacity = opacity
        self.cornerRadius = cornerRadius
        self.rotationDegrees = rotationDegrees
        self.borderWidth = borderWidth
        self.borderColorHex = borderColorHex
        self.enterTransition = enterTransition
        self.exitTransition = exitTransition
        self.hotkey = hotkey
        self.shapeKind = shapeKind
        self.chromaKey = chromaKey
        self.dropShadow = dropShadow
        self.actionConfig = actionConfig
        self.originalFileName = originalFileName
        self.relativeSubfolder = relativeSubfolder
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, sourceType, frame, cropInsets, zIndex, isVisible, isLocked
        case opacity, cornerRadius, rotationDegrees, borderWidth, borderColorHex
        case enterTransition, exitTransition, hotkey, shapeKind, chromaKey, dropShadow, actionConfig
        case originalFileName, relativeSubfolder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        sourceType = try c.decode(SourceType.self, forKey: .sourceType)
        frame = try c.decode(CGRect.self, forKey: .frame)
        cropInsets = (try c.decodeIfPresent(LayerCropInsets.self, forKey: .cropInsets) ?? .zero).clamped()
        zIndex = try c.decode(Int.self, forKey: .zIndex)
        isVisible = try c.decode(Bool.self, forKey: .isVisible)
        isLocked = try c.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
        opacity = try c.decode(CGFloat.self, forKey: .opacity)
        cornerRadius = try c.decode(CGFloat.self, forKey: .cornerRadius)
        rotationDegrees = try c.decode(CGFloat.self, forKey: .rotationDegrees)
        borderWidth = try c.decode(CGFloat.self, forKey: .borderWidth)
        borderColorHex = try c.decodeIfPresent(String.self, forKey: .borderColorHex)
        enterTransition = try c.decodeIfPresent(LayerTransition.self, forKey: .enterTransition) ?? .fade(duration: 0.25, easing: .easeOut)
        exitTransition = try c.decodeIfPresent(LayerTransition.self, forKey: .exitTransition) ?? .fade(duration: 0.25, easing: .easeIn)
        hotkey = try c.decodeIfPresent(SoundEffectHotkey.self, forKey: .hotkey)
        shapeKind = try c.decodeIfPresent(LayerShapeKind.self, forKey: .shapeKind) ?? .rectangle
        chromaKey = try c.decodeIfPresent(ChromaKeyConfig.self, forKey: .chromaKey) ?? ChromaKeyConfig()
        dropShadow = try c.decodeIfPresent(LayerDropShadowConfig.self, forKey: .dropShadow) ?? LayerDropShadowConfig()
        actionConfig = try c.decodeIfPresent(LayerActionConfig.self, forKey: .actionConfig) ?? LayerActionConfig()
        originalFileName = try c.decodeIfPresent(String.self, forKey: .originalFileName)
        relativeSubfolder = try c.decodeIfPresent(String.self, forKey: .relativeSubfolder)
    }

    public var hasActiveTransition: Bool {
        enterTransition.isActive || exitTransition.isActive
    }

    public var hasConfiguredAction: Bool {
        actionConfig.isConfigured
    }

    public var hasMissingTransitionForAction: Bool {
        switch actionConfig.eventTrigger {
        case .atEndOfInTransition:
            return !enterTransition.isActive
        case .atEndOfOutTransition:
            return !exitTransition.isActive
        default:
            return false
        }
    }

    /// Best-known filename for file-backed media layers (Image, GIF, Movie, or Local HTML Web Widget).
    public var expectedMediaFileName: String? {
        if let explicit = originalFileName?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        switch sourceType {
        case .image(let bookmark), .video(let bookmark, _):
            if let fromBookmark = UploadQueueItem.filenameFromBookmark(bookmark), !fromBookmark.isEmpty {
                return fromBookmark
            }
            return name.isEmpty ? nil : name
        case .webWidget(let cfg):
            if let explicit = cfg.localFileName?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let bm = cfg.localFileBookmark,
               let fromBookmark = UploadQueueItem.filenameFromBookmark(bm), !fromBookmark.isEmpty {
                return fromBookmark
            }
            return nil
        case .camera, .screenShare, .text, .shape, .liveChat:
            return nil
        }
    }
}

public struct LiveChatLayerConfig: Codable, Hashable, Sendable {
    public var maxVisibleMessages: Int
    public var fontSize: CGFloat
    public var showTimestamps: Bool
    public var showBadges: Bool
    public var backgroundOpacity: Double
    public var cornerRadius: CGFloat

    public init(
        maxVisibleMessages: Int = 6,
        fontSize: CGFloat = 24,
        showTimestamps: Bool = false,
        showBadges: Bool = true,
        backgroundOpacity: Double = 0.65,
        cornerRadius: CGFloat = 14
    ) {
        self.maxVisibleMessages = max(1, min(15, maxVisibleMessages))
        self.fontSize = max(12, min(48, fontSize))
        self.showTimestamps = showTimestamps
        self.showBadges = showBadges
        self.backgroundOpacity = max(0, min(1, backgroundOpacity))
        self.cornerRadius = max(0, min(32, cornerRadius))
    }

    private enum CodingKeys: String, CodingKey {
        case maxVisibleMessages, fontSize, showTimestamps, showBadges, backgroundOpacity, cornerRadius
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxVisibleMessages = max(1, min(15, try c.decodeIfPresent(Int.self, forKey: .maxVisibleMessages) ?? 6))
        fontSize = max(12, min(48, try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? 24))
        showTimestamps = try c.decodeIfPresent(Bool.self, forKey: .showTimestamps) ?? false
        showBadges = try c.decodeIfPresent(Bool.self, forKey: .showBadges) ?? true
        backgroundOpacity = max(0, min(1, try c.decodeIfPresent(Double.self, forKey: .backgroundOpacity) ?? 0.65))
        cornerRadius = max(0, min(32, try c.decodeIfPresent(CGFloat.self, forKey: .cornerRadius) ?? 14))
    }
}

public struct WebWidgetLayerConfig: Codable, Hashable, Sendable {
    public var urlString: String
    public var localFileBookmark: Data?
    /// Portable filename for local HTML web widgets (e.g. "overlay.html") for cross-Mac scene sharing.
    public var localFileName: String?
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var targetFPS: Int
    public var customCSS: String
    public var transparentBackground: Bool
    public var isMuted: Bool

    public init(
        urlString: String = "",
        localFileBookmark: Data? = nil,
        localFileName: String? = nil,
        pixelWidth: Int = 1280,
        pixelHeight: Int = 720,
        targetFPS: Int = 20,
        customCSS: String = "",
        transparentBackground: Bool = true,
        isMuted: Bool = false
    ) {
        self.urlString = urlString
        self.localFileBookmark = localFileBookmark
        self.localFileName = localFileName
        self.pixelWidth = max(160, min(3840, pixelWidth))
        self.pixelHeight = max(90, min(2160, pixelHeight))
        self.targetFPS = max(1, min(30, targetFPS))
        self.customCSS = customCSS
        self.transparentBackground = transparentBackground
        self.isMuted = isMuted
    }

    private enum CodingKeys: String, CodingKey {
        case urlString, localFileBookmark, localFileName, pixelWidth, pixelHeight
        case targetFPS, customCSS, transparentBackground, isMuted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        urlString = try c.decodeIfPresent(String.self, forKey: .urlString) ?? ""
        localFileBookmark = try c.decodeIfPresent(Data.self, forKey: .localFileBookmark)
        localFileName = try c.decodeIfPresent(String.self, forKey: .localFileName)
        pixelWidth = max(160, min(3840, try c.decodeIfPresent(Int.self, forKey: .pixelWidth) ?? 1280))
        pixelHeight = max(90, min(2160, try c.decodeIfPresent(Int.self, forKey: .pixelHeight) ?? 720))
        targetFPS = max(1, min(30, try c.decodeIfPresent(Int.self, forKey: .targetFPS) ?? 20))
        customCSS = try c.decodeIfPresent(String.self, forKey: .customCSS) ?? ""
        transparentBackground = try c.decodeIfPresent(Bool.self, forKey: .transparentBackground) ?? true
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
    }
}

public enum SourceType: Codable, Hashable, Sendable {
    case camera(deviceID: String)
    case screenShare(displayHint: String?)
    case image(bookmark: Data)
    case video(bookmark: Data, options: VideoPlaybackOptions)
    case text(content: String, style: TextOverlayStyle)
    case shape(fillColorHex: String)
    case liveChat(LiveChatLayerConfig)
    case webWidget(WebWidgetLayerConfig)

    /// Returns `true` for media/video sources that support Green Screen (Chroma Key) transparency & background blur.
    public var supportsChromaKey: Bool {
        switch self {
        case .camera, .screenShare, .image, .video:
            return true
        case .text, .shape, .liveChat, .webWidget:
            return false
        }
    }

    /// Returns `true` for non-text layers that use the layer Drop Shadow sticky panel (text layers keep drop shadow inside Text Settings).
    public var supportsLayerDropShadow: Bool {
        if case .text = self { return false }
        return true
    }
}

public struct VideoPlaybackOptions: Codable, Hashable, Sendable {
    public var autoPlay: Bool
    public var loop: Bool
    public var hideOnFinish: Bool
    public var resetOnShow: Bool
    public var isMuted: Bool

    public init(
        autoPlay: Bool = true,
        loop: Bool = false,
        hideOnFinish: Bool = true,
        resetOnShow: Bool = true,
        isMuted: Bool = false
    ) {
        self.autoPlay = autoPlay
        self.loop = loop
        self.hideOnFinish = hideOnFinish
        self.resetOnShow = resetOnShow
        self.isMuted = isMuted
    }
}

public enum TextAlignmentOption: String, Codable, CaseIterable, Sendable {
    case leading, center, trailing
}

public struct TextOverlayStyle: Codable, Hashable, Sendable {
    public var fontName: String
    public var fontSize: CGFloat
    public var textColorHex: String
    public var backgroundColorHex: String?
    public var horizontalPadding: CGFloat
    public var verticalPadding: CGFloat
    public var alignment: TextAlignmentOption
    public var isLowerThird: Bool
    /// Optional RTF-encoded `NSAttributedString` supporting mixed fonts, sizes, styles, and colors.
    public var richTextRTFData: Data?
    /// Line-height multiplier (`0.8 ... 2.5`, default `1.15`).
    public var lineHeightMultiple: CGFloat
    /// Whether to draw a drop shadow behind the text.
    public var hasDropShadow: Bool
    /// Drop shadow direction angle in degrees (`0...360`; `0°` = right, `90°` = down, `180°` = left, `270°` = up).
    public var shadowAngleDegrees: CGFloat
    /// Drop shadow blur radius / size in points (`0...50`, default `6`).
    public var shadowBlurRadius: CGFloat
    /// Drop shadow offset distance in points (`0...50`, default `2`).
    public var shadowOffsetDistance: CGFloat
    /// Drop shadow intensity percentage (`0...200`, default `75`).
    public var shadowIntensity: CGFloat

    public init(
        fontName: String = "HelveticaNeue-Bold",
        fontSize: CGFloat = 48,
        textColorHex: String = "#FFFFFF",
        backgroundColorHex: String? = "#000000AA",
        horizontalPadding: CGFloat = 20,
        verticalPadding: CGFloat = 10,
        alignment: TextAlignmentOption = .leading,
        isLowerThird: Bool = false,
        richTextRTFData: Data? = nil,
        lineHeightMultiple: CGFloat = 1.15,
        hasDropShadow: Bool = true,
        shadowAngleDegrees: CGFloat = 90,
        shadowBlurRadius: CGFloat = 6,
        shadowOffsetDistance: CGFloat = 2,
        shadowIntensity: CGFloat = 75
    ) {
        self.fontName = fontName
        self.fontSize = fontSize
        self.textColorHex = textColorHex
        self.backgroundColorHex = backgroundColorHex
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.alignment = alignment
        self.isLowerThird = isLowerThird
        self.richTextRTFData = richTextRTFData
        self.lineHeightMultiple = lineHeightMultiple
        self.hasDropShadow = hasDropShadow
        self.shadowAngleDegrees = shadowAngleDegrees
        self.shadowBlurRadius = shadowBlurRadius
        self.shadowOffsetDistance = shadowOffsetDistance
        self.shadowIntensity = shadowIntensity
    }

    private enum CodingKeys: String, CodingKey {
        case fontName, fontSize, textColorHex, backgroundColorHex
        case horizontalPadding, verticalPadding, alignment, isLowerThird
        case richTextRTFData, lineHeightMultiple, hasDropShadow
        case shadowAngleDegrees, shadowBlurRadius, shadowOffsetDistance, shadowIntensity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? "HelveticaNeue-Bold"
        fontSize = try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? 48
        textColorHex = try c.decodeIfPresent(String.self, forKey: .textColorHex) ?? "#FFFFFF"
        backgroundColorHex = try c.decodeIfPresent(String.self, forKey: .backgroundColorHex)
        horizontalPadding = try c.decodeIfPresent(CGFloat.self, forKey: .horizontalPadding) ?? 20
        verticalPadding = try c.decodeIfPresent(CGFloat.self, forKey: .verticalPadding) ?? 10
        alignment = try c.decodeIfPresent(TextAlignmentOption.self, forKey: .alignment) ?? .leading
        isLowerThird = try c.decodeIfPresent(Bool.self, forKey: .isLowerThird) ?? false
        richTextRTFData = try c.decodeIfPresent(Data.self, forKey: .richTextRTFData)
        lineHeightMultiple = try c.decodeIfPresent(CGFloat.self, forKey: .lineHeightMultiple) ?? 1.15
        hasDropShadow = try c.decodeIfPresent(Bool.self, forKey: .hasDropShadow) ?? true
        shadowAngleDegrees = try c.decodeIfPresent(CGFloat.self, forKey: .shadowAngleDegrees) ?? 90
        shadowBlurRadius = try c.decodeIfPresent(CGFloat.self, forKey: .shadowBlurRadius) ?? 6
        shadowOffsetDistance = try c.decodeIfPresent(CGFloat.self, forKey: .shadowOffsetDistance) ?? 2
        shadowIntensity = try c.decodeIfPresent(CGFloat.self, forKey: .shadowIntensity) ?? 75
    }
}

/// Standard CSS cubic-bezier control points `(x1, y1, x2, y2)` with fixed endpoints `(0, 0)` and `(1, 1)`.
/// `x1` and `x2` are clamped to `0.0...1.0`; `y1` and `y2` allow overshoot (`-1.0...2.0`).
public struct CubicBezierCurve: Codable, Hashable, Sendable {
    public var x1: Double
    public var y1: Double
    public var x2: Double
    public var y2: Double

    public static let minX: Double = 0.0
    public static let maxX: Double = 1.0
    public static let minY: Double = -1.0
    public static let maxY: Double = 2.0

    public init(x1: Double, y1: Double, x2: Double, y2: Double) {
        self.x1 = Self.clampX(x1)
        self.y1 = Self.clampY(y1)
        self.x2 = Self.clampX(x2)
        self.y2 = Self.clampY(y2)
    }

    private enum CodingKeys: String, CodingKey {
        case x1, y1, x2, y2
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rx1 = try c.decodeIfPresent(Double.self, forKey: .x1) ?? 0.25
        let ry1 = try c.decodeIfPresent(Double.self, forKey: .y1) ?? 0.10
        let rx2 = try c.decodeIfPresent(Double.self, forKey: .x2) ?? 0.25
        let ry2 = try c.decodeIfPresent(Double.self, forKey: .y2) ?? 1.00
        self.init(x1: rx1, y1: ry1, x2: rx2, y2: ry2)
    }

    public static func clampX(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return max(minX, min(maxX, value))
    }

    public static func clampY(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return max(minY, min(maxY, value))
    }

    public static func roundHundredths(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    public static func parseCoordinate(_ raw: String, isX: Bool) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return isX ? clampX(roundHundredths(value)) : clampY(roundHundredths(value))
    }

    public static func stepCoordinate(_ current: Double, up: Bool, shiftHeld: Bool, isX: Bool) -> Double {
        let delta = shiftHeld ? 0.10 : 0.01
        let candidate = roundHundredths(current + (up ? delta : -delta))
        return isX ? clampX(candidate) : clampY(candidate)
    }

    /// Parses a CSS string such as `"cubic-bezier(0.34, 1.56, 0.64, 1.00)"` or `"0.34, 1.56, 0.64, 1.00"`.
    public static func parseCSSString(_ raw: String) -> CubicBezierCurve? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = cleaned.firstIndex(of: "("), let close = cleaned.lastIndex(of: ")"), open < close {
            cleaned = String(cleaned[cleaned.index(after: open)..<close])
        }
        let parts = cleaned.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 4,
              let x1 = Double(parts[0]), x1.isFinite,
              let y1 = Double(parts[1]), y1.isFinite,
              let x2 = Double(parts[2]), x2.isFinite,
              let y2 = Double(parts[3]), y2.isFinite else {
            return nil
        }
        return CubicBezierCurve(
            x1: roundHundredths(x1),
            y1: roundHundredths(y1),
            x2: roundHundredths(x2),
            y2: roundHundredths(y2)
        )
    }

    public func approximatelyEquals(_ other: CubicBezierCurve, tolerance: Double = 0.005) -> Bool {
        abs(x1 - other.x1) <= tolerance &&
        abs(y1 - other.y1) <= tolerance &&
        abs(x2 - other.x2) <= tolerance &&
        abs(y2 - other.y2) <= tolerance
    }

    public var formattedParameters: String {
        String(format: "%.2f, %.2f, %.2f, %.2f", x1, y1, x2, y2)
    }
}

public enum TransitionEasing: Codable, Hashable, CaseIterable, Sendable {
    case linear
    case ease
    case easeOut
    case easeIn
    case easeInOut
    case overshoot
    case custom(CubicBezierCurve)

    /// Built-in curves shown at the top of the Transition Curve menu (kept as `allCases` for backward compatibility).
    public static var allCases: [TransitionEasing] {
        [.linear, .ease, .easeOut, .easeIn, .easeInOut, .overshoot]
    }

    public var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    public var customCurve: CubicBezierCurve? {
        if case .custom(let curve) = self { return curve }
        return nil
    }

    public var displayName: String {
        switch self {
        case .linear: return "Linear"
        case .ease: return "Ease"
        case .easeOut: return "Ease-Out"
        case .easeIn: return "Ease-In"
        case .easeInOut: return "Ease-In-Out"
        case .overshoot: return "Overshoot (Back)"
        case .custom(let curve): return "Custom - Cubic-Bezier (\(curve.formattedParameters))"
        }
    }

    public var controlPoints: CubicBezierCurve {
        switch self {
        case .linear:
            return CubicBezierCurve(x1: 0.0, y1: 0.0, x2: 1.0, y2: 1.0)
        case .ease:
            return CubicBezierCurve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1.0)
        case .easeOut:
            return CubicBezierCurve(x1: 0.0, y1: 0.0, x2: 0.58, y2: 1.0)
        case .easeIn:
            return CubicBezierCurve(x1: 0.42, y1: 0.0, x2: 1.0, y2: 1.0)
        case .easeInOut:
            return CubicBezierCurve(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0)
        case .overshoot:
            return CubicBezierCurve(x1: 0.34, y1: 1.56, x2: 0.64, y2: 1.0)
        case .custom(let curve):
            return curve
        }
    }

    public var summaryDescription: String {
        switch self {
        case .linear:
            return "Constant speed from start to finish."
        case .ease:
            return "Starts moderately fast, accelerates in the middle, slows smoothly at the end."
        case .easeOut:
            return "Starts at peak velocity and decelerates smoothly to a stop."
        case .easeIn:
            return "Starts slowly and accelerates to the end."
        case .easeInOut:
            return "Symmetrical acceleration and deceleration."
        case .overshoot:
            return "Accelerates past the target before settling back into place."
        case .custom(let curve):
            return "Custom cubic-bezier(\(curve.formattedParameters))."
        }
    }

    private enum CodingKeys: String, CodingKey {
        case custom
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let raw = try? single.decode(String.self) {
            switch raw {
            case "linear": self = .linear
            case "ease": self = .ease
            case "easeOut": self = .easeOut
            case "easeIn": self = .easeIn
            case "easeInOut": self = .easeInOut
            case "overshoot": self = .overshoot
            default:
                if let parsed = CubicBezierCurve.parseCSSString(raw) {
                    self = .custom(parsed)
                } else {
                    self = .easeOut
                }
            }
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let curve = try container.decodeIfPresent(CubicBezierCurve.self, forKey: .custom) {
            self = .custom(curve)
            return
        }

        if let directCurve = try? CubicBezierCurve(from: decoder) {
            self = .custom(directCurve)
            return
        }

        self = .easeOut
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .linear:
            var single = encoder.singleValueContainer()
            try single.encode("linear")
        case .ease:
            var single = encoder.singleValueContainer()
            try single.encode("ease")
        case .easeOut:
            var single = encoder.singleValueContainer()
            try single.encode("easeOut")
        case .easeIn:
            var single = encoder.singleValueContainer()
            try single.encode("easeIn")
        case .easeInOut:
            var single = encoder.singleValueContainer()
            try single.encode("easeInOut")
        case .overshoot:
            var single = encoder.singleValueContainer()
            try single.encode("overshoot")
        case .custom(let curve):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(curve, forKey: .custom)
        }
    }
}

/// Global user-saved cubic-bezier transition curve preset (shared across all profiles).
public struct TransitionCurvePreset: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var curve: CubicBezierCurve
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        curve: CubicBezierCurve,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.curve = curve
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, curve, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Custom Curve"
        curve = try c.decodeIfPresent(CubicBezierCurve.self, forKey: .curve) ?? TransitionEasing.easeOut.controlPoints
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

/// Portable `.camslammcurve` JSON file format for saving and loading custom cubic-bezier curves.
public struct TransitionCurvePresetFile: Codable, Equatable, Sendable {
    public static let fileExtension = "camslammcurve"

    public var version: Int
    public var name: String
    public var curve: CubicBezierCurve

    public init(version: Int = 1, name: String, curve: CubicBezierCurve) {
        self.version = version
        self.name = name
        self.curve = curve
    }

    private enum CodingKeys: String, CodingKey {
        case version, name, curve
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Imported Curve"
        curve = try c.decode(CubicBezierCurve.self, forKey: .curve)
    }
}

public enum TransitionCurvePresetError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case duplicateName(String)
    case presetNotFound
    case invalidCurveFile

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Please enter a unique name for the transition curve preset."
        case .duplicateName(let name):
            return "A curve named \"\(name)\" already exists. Please enter a unique name."
        case .presetNotFound:
            return "The selected curve preset could not be found."
        case .invalidCurveFile:
            return "The selected file is not a valid CamSlamm transition curve file."
        }
    }
}

public enum SlideEdge: String, Codable, CaseIterable, Sendable {
    case left, right, top, bottom

    public var displayName: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        case .top: return "Top"
        case .bottom: return "Bottom"
        }
    }

    public var symbolName: String {
        switch self {
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        case .top: return "arrow.up"
        case .bottom: return "arrow.down"
        }
    }
}

public enum LayerTransitionPhase: String, Codable, Sendable {
    case `in`
    case out
}

public enum LayerTransitionEffectKind: String, Codable, CaseIterable, Sendable {
    case none
    case fade
    case slide

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .fade: return "Fade"
        case .slide: return "Slide"
        }
    }
}

public enum LayerTransition: Codable, Hashable, Sendable {
    case none
    case fade(duration: TimeInterval, easing: TransitionEasing = .easeOut)
    case slide(edge: SlideEdge, duration: TimeInterval, easing: TransitionEasing = .easeOut)
    case slideAndFade(edge: SlideEdge, duration: TimeInterval, easing: TransitionEasing = .easeOut)

    public static let minDuration: TimeInterval = 0.0
    public static let maxDuration: TimeInterval = 60.0
    public static let defaultDuration: TimeInterval = 0.35

    public static func clampDuration(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return 0.0 }
        let clamped = max(minDuration, min(maxDuration, seconds))
        return (clamped * 100.0).rounded() / 100.0
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        String(format: "%.2f", clampDuration(seconds))
    }

    public static func parseDuration(_ raw: String) -> TimeInterval? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "s", with: "", options: .caseInsensitive)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return clampDuration(value)
    }

    public static func stepDuration(_ current: TimeInterval, up: Bool, shiftHeld: Bool) -> TimeInterval {
        let delta = shiftHeld ? 1.0 : 0.10
        return clampDuration(current + (up ? delta : -delta))
    }

    public var effectKind: LayerTransitionEffectKind {
        switch self {
        case .none:
            return .none
        case .fade:
            return .fade
        case .slide, .slideAndFade:
            return .slide
        }
    }

    public var slideEdge: SlideEdge {
        switch self {
        case .none, .fade:
            return .left
        case .slide(let edge, _, _), .slideAndFade(let edge, _, _):
            return edge
        }
    }

    public var isActive: Bool {
        switch self {
        case .none:
            return false
        case .fade(let duration, _),
             .slide(_, let duration, _),
             .slideAndFade(_, let duration, _):
            return duration > 0.0001
        }
    }

    public static func make(
        kind: LayerTransitionEffectKind,
        edge: SlideEdge = .left,
        duration: TimeInterval,
        easing: TransitionEasing
    ) -> LayerTransition {
        let clamped = clampDuration(duration)
        switch kind {
        case .none:
            return .none
        case .fade:
            return .fade(duration: clamped, easing: easing)
        case .slide:
            return .slide(edge: edge, duration: clamped, easing: easing)
        }
    }
}

// MARK: - Layer Actions (UUID-Safe Interactive & Lifecycle Triggers)

public enum LayerActionEventTrigger: String, Codable, CaseIterable, Sendable {
    case none
    case afterSceneOpened
    case afterSceneExited
    case atEndOfInTransition
    case atEndOfOutTransition
    case atEndOfPlayback

    public var displayName: String {
        switch self {
        case .none:
            return "None"
        case .afterSceneOpened:
            return "After Scene is First Opened"
        case .afterSceneExited:
            return "After Scene is Exited"
        case .atEndOfInTransition:
            return "At End of In Transition"
        case .atEndOfOutTransition:
            return "At End of Out Transition"
        case .atEndOfPlayback:
            return "At End of Playback"
        }
    }

    public static func availableTriggers(supportsPlaybackEnd: Bool) -> [LayerActionEventTrigger] {
        if supportsPlaybackEnd {
            return [.none, .afterSceneOpened, .afterSceneExited, .atEndOfInTransition, .atEndOfOutTransition, .atEndOfPlayback]
        }
        return [.none, .afterSceneOpened, .afterSceneExited, .atEndOfInTransition, .atEndOfOutTransition]
    }
}

public enum LayerActionKindCategory: String, CaseIterable, Sendable {
    case none
    case optionClickLayer
    case hideLayer
    case showLayer
    case goToScene
    case goToNextScene
    case goToPreviousScene
    case togglePauseRecording
    case endRecording

    public var displayName: String {
        switch self {
        case .none:
            return "None"
        case .optionClickLayer:
            return "Option-Click on layer:"
        case .hideLayer:
            return "Hide layer:"
        case .showLayer:
            return "Show layer:"
        case .goToScene:
            return "Go to Scene:"
        case .goToNextScene:
            return "Go to Next Scene in Profile"
        case .goToPreviousScene:
            return "Go to Previous Scene in Profile"
        case .togglePauseRecording:
            return "Pause / Resume Recording"
        case .endRecording:
            return "End Recording"
        }
    }
}

public enum LayerActionKind: Codable, Hashable, Sendable {
    case none
    case optionClickLayer(targetLayerID: UUID)
    case hideLayer(targetLayerID: UUID?)
    case showLayer(targetLayerID: UUID?)
    case goToScene(targetSceneID: UUID)
    case goToNextScene
    case goToPreviousScene
    case togglePauseRecording
    case endRecording

    public var category: LayerActionKindCategory {
        switch self {
        case .none: return .none
        case .optionClickLayer: return .optionClickLayer
        case .hideLayer: return .hideLayer
        case .showLayer: return .showLayer
        case .goToScene: return .goToScene
        case .goToNextScene: return .goToNextScene
        case .goToPreviousScene: return .goToPreviousScene
        case .togglePauseRecording: return .togglePauseRecording
        case .endRecording: return .endRecording
        }
    }
}

public struct LayerActionConfig: Codable, Hashable, Sendable {
    public var triggerOnOptionClick: Bool
    public var eventTrigger: LayerActionEventTrigger
    public var action: LayerActionKind

    public init(
        triggerOnOptionClick: Bool = false,
        eventTrigger: LayerActionEventTrigger = .none,
        action: LayerActionKind = .none
    ) {
        self.triggerOnOptionClick = triggerOnOptionClick
        self.eventTrigger = eventTrigger
        self.action = action
    }

    private enum CodingKeys: String, CodingKey {
        case triggerOnOptionClick, eventTrigger, action
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        triggerOnOptionClick = try c.decodeIfPresent(Bool.self, forKey: .triggerOnOptionClick) ?? false
        eventTrigger = try c.decodeIfPresent(LayerActionEventTrigger.self, forKey: .eventTrigger) ?? .none
        action = try c.decodeIfPresent(LayerActionKind.self, forKey: .action) ?? .none
    }

    public var isConfigured: Bool {
        action != .none && (triggerOnOptionClick || eventTrigger != .none)
    }
}

// MARK: - YouTube Profile & Thumbnail Template

public struct YouTubeChannelConfig: Codable, Sendable {
    public var channelID: String
    public var channelTitle: String
    public var defaultPrivacyStatus: YouTubePrivacyStatus
    public var defaultCategoryID: String
    public var defaultDescriptionFooter: String
    public var defaultTags: [String]
    public var thumbnailTemplate: ThumbnailTemplate?

    public init(
        channelID: String,
        channelTitle: String,
        defaultPrivacyStatus: YouTubePrivacyStatus = .private,
        defaultCategoryID: String = "22",
        defaultDescriptionFooter: String = "",
        defaultTags: [String] = [],
        thumbnailTemplate: ThumbnailTemplate? = nil
    ) {
        self.channelID = channelID
        self.channelTitle = channelTitle
        self.defaultPrivacyStatus = defaultPrivacyStatus
        self.defaultCategoryID = defaultCategoryID
        self.defaultDescriptionFooter = defaultDescriptionFooter
        self.defaultTags = defaultTags
        self.thumbnailTemplate = thumbnailTemplate
    }
}

public enum YouTubePrivacyStatus: String, Codable, CaseIterable, Sendable {
    case `private` = "private"
    case unlisted = "unlisted"
    case `public` = "public"
    case scheduled = "scheduled"

    /// Value sent to YouTube Data API v3 `status.privacyStatus` (`scheduled` requires `"private"` + `publishAt`).
    public var apiPrivacyValue: String {
        switch self {
        case .private, .scheduled: return "private"
        case .unlisted: return "unlisted"
        case .public: return "public"
        }
    }
}

public struct ThumbnailTemplate: Codable, Sendable {
    public var isEnabled: Bool
    public var provider: AIImageProvider
    public var stylePrompt: String
    public var referenceImageBookmark: Data?
    public var captureFrameFromCamera: Bool
    public var maxTextWords: Int

    public init(
        isEnabled: Bool = true,
        provider: AIImageProvider = .gemini,
        stylePrompt: String = "",
        referenceImageBookmark: Data? = nil,
        captureFrameFromCamera: Bool = true,
        maxTextWords: Int = 4
    ) {
        self.isEnabled = isEnabled
        self.provider = provider
        self.stylePrompt = stylePrompt
        self.referenceImageBookmark = referenceImageBookmark
        self.captureFrameFromCamera = captureFrameFromCamera
        self.maxTextWords = maxTextWords
    }
}

public enum AIImageProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case gemini = "Gemini"
    case openAI = "ChatGPT"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .openAI: return "OpenAI (ChatGPT)"
        }
    }

    public var getAPIKeyURL: URL {
        switch self {
        case .gemini:
            return URL(string: "https://aistudio.google.com/api-keys")!
        case .openAI:
            return URL(string: "https://platform.openai.com/home")!
        }
    }
}

public enum AIProviderResolver {
    /// Resolves which AI provider to use given the currently configured Keychain keys and user preference.
    /// - 0 keys -> `nil`
    /// - 1 key -> automatically uses that single configured provider
    /// - >1 keys -> uses `preferred` if configured, otherwise first configured provider
    public static func resolveActiveProvider(
        configuredProviders: [AIImageProvider],
        preferred: AIImageProvider?
    ) -> AIImageProvider? {
        guard !configuredProviders.isEmpty else { return nil }
        if configuredProviders.count == 1 {
            return configuredProviders[0]
        }
        if let preferred, configuredProviders.contains(preferred) {
            return preferred
        }
        return configuredProviders[0]
    }
}

public struct YouTubeVideoCategory: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public static let standardCategories: [YouTubeVideoCategory] = [
        YouTubeVideoCategory(id: "1", name: "Film & Animation"),
        YouTubeVideoCategory(id: "2", name: "Autos & Vehicles"),
        YouTubeVideoCategory(id: "10", name: "Music"),
        YouTubeVideoCategory(id: "15", name: "Pets & Animals"),
        YouTubeVideoCategory(id: "17", name: "Sports"),
        YouTubeVideoCategory(id: "19", name: "Travel & Events"),
        YouTubeVideoCategory(id: "20", name: "Gaming"),
        YouTubeVideoCategory(id: "22", name: "People & Blogs"),
        YouTubeVideoCategory(id: "23", name: "Comedy"),
        YouTubeVideoCategory(id: "24", name: "Entertainment"),
        YouTubeVideoCategory(id: "25", name: "News & Politics"),
        YouTubeVideoCategory(id: "26", name: "Howto & Style"),
        YouTubeVideoCategory(id: "27", name: "Education"),
        YouTubeVideoCategory(id: "28", name: "Science & Technology"),
        YouTubeVideoCategory(id: "29", name: "Nonprofits & Activism")
    ]

    public static func name(forID id: String) -> String {
        standardCategories.first(where: { $0.id == id })?.name ?? "Category \(id)"
    }

    public static func options(includingCustomID customID: String) -> [YouTubeVideoCategory] {
        if standardCategories.contains(where: { $0.id == customID }) || customID.isEmpty {
            return standardCategories
        }
        return standardCategories + [YouTubeVideoCategory(id: customID, name: "Category \(customID)")]
    }
}

// MARK: - Persistent Upload Queue

public enum UploadItemStatus: String, Codable, Sendable {
    case draft
    case transcribing
    case generatingThumbnail
    case queued
    case uploading
    case waitingForQuota
    case uploaded
    case failed
}

public struct ThumbnailPromptImageRef: Identifiable, Codable, Equatable, Sendable {
    public static let maxAllowedCount: Int = 10
    public static let maxPixelWidth: Int = 1280
    public static let maxPixelHeight: Int = 1280

    public var id: UUID
    public var filePath: String
    public var bookmark: Data?

    public init(id: UUID = UUID(), filePath: String, bookmark: Data? = nil) {
        self.id = id
        self.filePath = filePath
        self.bookmark = bookmark
    }

    public var oldFilename: String {
        let name = (filePath as NSString).lastPathComponent
        return name.isEmpty ? filePath : name
    }

    public func resolvedFileURL() -> URL? {
        if let bookmark {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let started = url.startAccessingSecurityScopedResource()
                defer {
                    if started { url.stopAccessingSecurityScopedResource() }
                }
                if !url.path.contains("/.Trash/") && FileManager.default.fileExists(atPath: url.path) {
                    return url
                }
            }
        }
        if !filePath.isEmpty && !filePath.contains("/.Trash/") && FileManager.default.fileExists(atPath: filePath) {
            return URL(fileURLWithPath: filePath)
        }
        return nil
    }

    /// Resolves and reads raw image bytes from disk (honoring App Sandbox security-scoped bookmarks
    /// and treating files moved to Trash as missing). Returns `nil` if the file is missing/unreadable.
    public func loadImageData() -> Data? {
        if let bookmark {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let started = url.startAccessingSecurityScopedResource()
                defer {
                    if started { url.stopAccessingSecurityScopedResource() }
                }
                if !url.path.contains("/.Trash/") && FileManager.default.fileExists(atPath: url.path),
                   let data = try? Data(contentsOf: url), !data.isEmpty {
                    return data
                }
            }
        }
        guard !filePath.isEmpty,
              !filePath.contains("/.Trash/"),
              FileManager.default.fileExists(atPath: filePath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    public var existsOnDisk: Bool {
        resolvedFileURL() != nil
    }
}

public struct ThumbnailPromptPreset: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var promptDescription: String
    public var images: [ThumbnailPromptImageRef]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        promptDescription: String,
        images: [ThumbnailPromptImageRef],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.promptDescription = promptDescription
        self.images = Array(images.prefix(ThumbnailPromptImageRef.maxAllowedCount))
        self.createdAt = createdAt
    }
}

public enum ThumbnailPresetError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case duplicateName(String)
    case tooManyImages(Int)
    case imageExceedsMaxDimensions(filename: String, width: Int, height: Int)
    case invalidImageFile(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Please enter a unique name for the preset."
        case .duplicateName(let name):
            return "A preset named \"\(name)\" already exists. Please enter a unique name."
        case .tooManyImages(let maxCount):
            return "You can add at most \(maxCount) prompt images."
        case .imageExceedsMaxDimensions(let filename, let width, let height):
            return "\"\(filename)\" is \(width)×\(height). Prompt image sizes must not be more than 1280×1280."
        case .invalidImageFile(let filename):
            return "Could not read image dimensions for \"\(filename)\"."
        }
    }
}

public struct VideoDescriptionPreset: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var descriptionText: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        descriptionText: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.descriptionText = descriptionText
        self.createdAt = createdAt
    }
}

public enum VideoDescriptionPresetError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case duplicateName(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Please enter a unique name for the description preset."
        case .duplicateName(let name):
            return "A description preset named \"\(name)\" already exists in this profile. Please enter a unique name."
        }
    }
}

public struct VideoTagsPreset: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var tags: [String]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        tags: [String],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.tags = tags
        self.createdAt = createdAt
    }
}

public enum VideoTagsPresetError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case duplicateName(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Please enter a unique name for the tags preset."
        case .duplicateName(let name):
            return "A tags preset named \"\(name)\" already exists in this profile. Please enter a unique name."
        }
    }
}

public struct VideoTitlePreset: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var titleText: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        titleText: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.titleText = YouTubeTitleValidator.clamp(titleText)
        self.createdAt = createdAt
    }
}

public enum VideoTitlePresetError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case duplicateName(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Please enter a unique name for the video title preset."
        case .duplicateName(let name):
            return "A video title preset named \"\(name)\" already exists in this profile. Please enter a unique name."
        }
    }
}

/// Generates collision-free auto-incremented preset names (e.g., `"AI Thumbnail Prompt 1"`, `"Video Title 2"`).
public enum QueuePresetNameGenerator {
    public static func nextUniqueName(prefix: String, existingNames: [String]) -> String {
        var index = 1
        while true {
            let candidate = "\(prefix) \(index)"
            let conflicts = existingNames.contains { existing in
                existing.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(candidate) == .orderedSame
            }
            if !conflicts {
                return candidate
            }
            index += 1
        }
    }
}

public struct YouTubeDescriptionValidationResult: Equatable, Sendable {
    public let illegalRanges: [NSRange]
    public let warnings: [String]
    public let utf8ByteCount: Int

    public var hasIllegalText: Bool {
        !illegalRanges.isEmpty || !warnings.isEmpty
    }

    public var summaryMessage: String {
        warnings.joined(separator: " ")
    }
}

/// Enforces YouTube Data API v3 (`snippet.title`) character limit (100 characters).
public enum YouTubeTitleValidator {
    public static let maxCharacters: Int = 100

    public static func clamp(_ text: String) -> String {
        guard text.count > maxCharacters else { return text }
        return String(text.prefix(maxCharacters))
    }
}

/// Validates YouTube Video Content Descriptions against YouTube Data API v3 (`snippet.description`) rules:
/// - Disallows angle brackets `<` and `>` (including HTML tags like `<b>...</b>` or `<3`).
/// - Disallows non-printing ASCII control characters (except tab, LF, CR).
/// - Enforces the 5,000-byte UTF-8 maximum length.
public enum YouTubeDescriptionValidator {
    public static let maxUTF8Bytes: Int = 5_000

    public static func validate(_ text: String) -> YouTubeDescriptionValidationResult {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var ranges: [NSRange] = []
        var warnings: [String] = []

        // 1. HTML tags (<tag...>) and any remaining standalone < or > angle brackets
        var foundHTMLTags = false
        var foundAngleBrackets = false
        var coveredTagRanges: [NSRange] = []

        if let tagRegex = try? NSRegularExpression(pattern: "</?[A-Za-z][^<>\\r\\n]*>|<!--[^\\r\\n]*?-->", options: []) {
            for match in tagRegex.matches(in: text, options: [], range: fullRange) {
                foundHTMLTags = true
                coveredTagRanges.append(match.range)
                ranges.append(match.range)
            }
        }

        for idx in 0..<nsText.length {
            let codeUnit = nsText.character(at: idx)
            if codeUnit == 0x003C || codeUnit == 0x003E { // '<' or '>'
                let alreadyCovered = coveredTagRanges.contains { NSLocationInRange(idx, $0) }
                if !alreadyCovered {
                    foundAngleBrackets = true
                    ranges.append(NSRange(location: idx, length: 1))
                }
            }
        }

        if foundHTMLTags && foundAngleBrackets {
            warnings.append("HTML tags and angle brackets (< or >) are not allowed in YouTube descriptions.")
        } else if foundHTMLTags {
            warnings.append("HTML tags (<...>) are not allowed in YouTube descriptions.")
        } else if foundAngleBrackets {
            warnings.append("Angle brackets (< or >) are not allowed in YouTube descriptions.")
        }

        // 2. Non-printing ASCII control characters (excluding \t 0x09, \n 0x0A, \r 0x0D)
        var foundControlChars = false
        for idx in 0..<nsText.length {
            let u = nsText.character(at: idx)
            let isIllegalControl = (u < 0x0020 && u != 0x0009 && u != 0x000A && u != 0x000D) || u == 0x007F
            if isIllegalControl {
                foundControlChars = true
                ranges.append(NSRange(location: idx, length: 1))
            }
        }
        if foundControlChars {
            warnings.append("Non-printing control characters are not allowed in YouTube descriptions.")
        }

        // 3. 5,000-byte UTF-8 ceiling (YouTube Data API v3 snippet.description limit)
        let byteCount = text.utf8.count
        if byteCount > maxUTF8Bytes {
            var runningBytes = 0
            var overflowUTF16Offset: Int?
            var utf16Cursor = 0
            for scalar in text.unicodeScalars {
                let scalarBytes = scalar.utf8.count
                if runningBytes + scalarBytes > maxUTF8Bytes {
                    overflowUTF16Offset = utf16Cursor
                    break
                }
                runningBytes += scalarBytes
                utf16Cursor += scalar.utf16.count
            }
            if let start = overflowUTF16Offset, start < nsText.length {
                ranges.append(NSRange(location: start, length: nsText.length - start))
            }
            warnings.append("Description exceeds YouTube's \(maxUTF8Bytes)-byte limit (\(byteCount)/\(maxUTF8Bytes) bytes).")
        }

        return YouTubeDescriptionValidationResult(
            illegalRanges: ranges,
            warnings: warnings,
            utf8ByteCount: byteCount
        )
    }
}

public struct UploadQueueItem: Identifiable, Codable, Sendable {
    public var id: UUID
    public var profileID: UUID
    public var createdAt: Date
    public var videoFileBookmark: Data
    public var sourceFilename: String?
    public var durationSeconds: TimeInterval
    public var fileSizeBytes: Int64

    public var title: String
    public var description: String
    public var tags: [String]
    public var privacyStatus: YouTubePrivacyStatus
    /// Optional scheduled future release date when `privacyStatus == .scheduled`.
    public var scheduledPublishAt: Date?
    public var categoryID: String

    public var transcript: String?
    public var aiDraftTitle: String?
    public var aiDraftDescription: String?
    public var aiDraftSynopsis: String?
    /// Per-AI-provider (`AIImageProvider.rawValue`) Auto-Generate AI Thumbnail prompt override for this video only.
    public var customAutoThumbnailPrompts: [String: String]?
    public var thumbnailPromptConcept: String?
    public var thumbnailPromptDescription: String?
    public var thumbnailPromptImages: [ThumbnailPromptImageRef]?
    public var selectedVideoTitlePresetID: UUID?
    public var selectedThumbnailPresetID: UUID?
    public var selectedVideoDescriptionPresetID: UUID?
    public var selectedVideoTagsPresetID: UUID?
    public var localThumbnailFilename: String?
    public var localThumbnailFilePath: String?
    public var generatedThumbnailFilenames: [String]?
    public var cameraFrameFilename: String?

    public var status: UploadItemStatus
    public var resumableSessionURI: String?
    public var bytesUploaded: Int64
    public var uploadedVideoID: String?
    public var thumbnailAttached: Bool
    public var lastError: String?
    public var nextRetryAfter: Date?

    /// Non-empty label for queue list display when `title` is empty: uses the video filename (never "Untitled Recording").
    public var sidebarDisplayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let slug = sourceFilename?.trimmingCharacters(in: .whitespacesAndNewlines), !slug.isEmpty {
            return slug
        }
        if let resolvedFilename = Self.filenameFromBookmark(videoFileBookmark), !resolvedFilename.isEmpty {
            return resolvedFilename
        }
        return "Video.mov"
    }

    public static func filenameFromBookmark(_ bookmark: Data) -> String? {
        var isStale = false
        if let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        if let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        if let pathString = String(data: bookmark, encoding: .utf8) {
            if let url = URL(string: pathString), url.isFileURL {
                let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { return name }
            }
            let rawLast = (pathString as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawLast.isEmpty { return rawLast }
        }
        return nil
    }

    public init(
        id: UUID = UUID(),
        profileID: UUID,
        createdAt: Date = Date(),
        videoFileBookmark: Data,
        sourceFilename: String? = nil,
        durationSeconds: TimeInterval,
        fileSizeBytes: Int64,
        title: String = "",
        description: String = "",
        tags: [String] = [],
        privacyStatus: YouTubePrivacyStatus = .private,
        scheduledPublishAt: Date? = nil,
        categoryID: String = "22",
        transcript: String? = nil,
        aiDraftTitle: String? = nil,
        aiDraftDescription: String? = nil,
        aiDraftSynopsis: String? = nil,
        customAutoThumbnailPrompts: [String: String]? = nil,
        thumbnailPromptConcept: String? = nil,
        thumbnailPromptDescription: String? = nil,
        thumbnailPromptImages: [ThumbnailPromptImageRef]? = nil,
        selectedVideoTitlePresetID: UUID? = nil,
        selectedThumbnailPresetID: UUID? = nil,
        selectedVideoDescriptionPresetID: UUID? = nil,
        selectedVideoTagsPresetID: UUID? = nil,
        localThumbnailFilename: String? = nil,
        localThumbnailFilePath: String? = nil,
        generatedThumbnailFilenames: [String]? = nil,
        cameraFrameFilename: String? = nil,
        status: UploadItemStatus = .draft,
        resumableSessionURI: String? = nil,
        bytesUploaded: Int64 = 0,
        uploadedVideoID: String? = nil,
        thumbnailAttached: Bool = false,
        lastError: String? = nil,
        nextRetryAfter: Date? = nil
    ) {
        self.id = id
        self.profileID = profileID
        self.createdAt = createdAt
        self.videoFileBookmark = videoFileBookmark
        self.sourceFilename = sourceFilename
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
        self.title = title
        self.description = description
        self.tags = tags
        self.privacyStatus = privacyStatus
        self.scheduledPublishAt = scheduledPublishAt
        self.categoryID = categoryID
        self.transcript = transcript
        self.aiDraftTitle = aiDraftTitle
        self.aiDraftDescription = aiDraftDescription
        self.aiDraftSynopsis = aiDraftSynopsis
        self.customAutoThumbnailPrompts = customAutoThumbnailPrompts
        self.thumbnailPromptConcept = thumbnailPromptConcept
        self.thumbnailPromptDescription = thumbnailPromptDescription
        self.thumbnailPromptImages = thumbnailPromptImages
        self.selectedVideoTitlePresetID = selectedVideoTitlePresetID
        self.selectedThumbnailPresetID = selectedThumbnailPresetID
        self.selectedVideoDescriptionPresetID = selectedVideoDescriptionPresetID
        self.selectedVideoTagsPresetID = selectedVideoTagsPresetID
        self.localThumbnailFilename = localThumbnailFilename
        self.localThumbnailFilePath = localThumbnailFilePath
        self.generatedThumbnailFilenames = generatedThumbnailFilenames
        self.cameraFrameFilename = cameraFrameFilename
        self.status = status
        self.resumableSessionURI = resumableSessionURI
        self.bytesUploaded = bytesUploaded
        self.uploadedVideoID = uploadedVideoID
        self.thumbnailAttached = thumbnailAttached
        self.lastError = lastError
        self.nextRetryAfter = nextRetryAfter
    }

    public var draftSnapshot: UploadQueueDraftSnapshot {
        UploadQueueDraftSnapshot(
            title: title,
            description: description,
            tags: tags,
            privacyStatus: privacyStatus,
            scheduledPublishAt: privacyStatus == .scheduled ? scheduledPublishAt : nil,
            categoryID: categoryID,
            thumbnailPromptDescription: {
                let trimmed = (thumbnailPromptDescription ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : thumbnailPromptDescription
            }(),
            thumbnailPromptImages: {
                guard let imgs = thumbnailPromptImages, !imgs.isEmpty else { return nil }
                return Array(imgs.prefix(ThumbnailPromptImageRef.maxAllowedCount))
            }(),
            selectedVideoTitlePresetID: selectedVideoTitlePresetID,
            selectedThumbnailPresetID: selectedThumbnailPresetID,
            selectedVideoDescriptionPresetID: selectedVideoDescriptionPresetID,
            selectedVideoTagsPresetID: selectedVideoTagsPresetID
        )
    }
}

/// Snapshot of user-editable metadata draft fields on an `UploadQueueItem`.
/// Deliberately excludes `transcript`, `aiDraft*`, `localThumbnailFilename`, `localThumbnailFilePath`,
/// and `generatedThumbnailFilenames` so discarding or reverting edits always retains them.
public struct UploadQueueDraftSnapshot: Equatable, Sendable {
    public var title: String
    public var description: String
    public var tags: [String]
    public var privacyStatus: YouTubePrivacyStatus
    public var scheduledPublishAt: Date?
    public var categoryID: String
    public var thumbnailPromptDescription: String?
    public var thumbnailPromptImages: [ThumbnailPromptImageRef]?
    public var selectedVideoTitlePresetID: UUID?
    public var selectedThumbnailPresetID: UUID?
    public var selectedVideoDescriptionPresetID: UUID?
    public var selectedVideoTagsPresetID: UUID?

    public init(
        title: String,
        description: String,
        tags: [String],
        privacyStatus: YouTubePrivacyStatus,
        scheduledPublishAt: Date? = nil,
        categoryID: String,
        thumbnailPromptDescription: String?,
        thumbnailPromptImages: [ThumbnailPromptImageRef]?,
        selectedVideoTitlePresetID: UUID? = nil,
        selectedThumbnailPresetID: UUID?,
        selectedVideoDescriptionPresetID: UUID?,
        selectedVideoTagsPresetID: UUID? = nil
    ) {
        self.title = title
        self.description = description
        self.tags = tags
        self.privacyStatus = privacyStatus
        self.scheduledPublishAt = scheduledPublishAt
        self.categoryID = categoryID
        self.thumbnailPromptDescription = thumbnailPromptDescription
        self.thumbnailPromptImages = thumbnailPromptImages
        self.selectedVideoTitlePresetID = selectedVideoTitlePresetID
        self.selectedThumbnailPresetID = selectedThumbnailPresetID
        self.selectedVideoDescriptionPresetID = selectedVideoDescriptionPresetID
        self.selectedVideoTagsPresetID = selectedVideoTagsPresetID
    }
}

// MARK: - Sound Effects & HH:MM:SS.mm Timecode Utilities

public struct SoundEffectHotkey: Codable, Hashable, Sendable {
    public var keyCode: UInt16
    /// Portable modifier bitmask: bit 0 = Control (⌃), bit 1 = Option (⌥), bit 2 = Shift (⇧), bit 3 = Command (⌘).
    public var modifierMask: UInt32
    public var keyLabel: String

    public static let controlBit: UInt32 = 1 << 0
    public static let optionBit: UInt32  = 1 << 1
    public static let shiftBit: UInt32   = 1 << 2
    public static let commandBit: UInt32 = 1 << 3

    public init(keyCode: UInt16, modifierMask: UInt32, keyLabel: String) {
        self.keyCode = keyCode
        self.modifierMask = modifierMask
        self.keyLabel = keyLabel
    }

    public var displayString: String {
        var prefix = ""
        if (modifierMask & Self.commandBit) != 0 { prefix += "⌘" }
        if (modifierMask & Self.optionBit) != 0 { prefix += "⌥" }
        if (modifierMask & Self.shiftBit) != 0 { prefix += "⇧" }
        if (modifierMask & Self.controlBit) != 0 { prefix += "⌃" }
        return prefix + keyLabel
    }

    /// Default scene activation hotkeys in order: `⌘⌥1` ... `⌘⌥9`, `⌘⌥0` (stops at 0).
    public static let defaultSceneNumberHotkeys: [SoundEffectHotkey] = {
        let mask = commandBit | optionBit
        let pairs: [(UInt16, String)] = [
            (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"),
            (22, "6"), (26, "7"), (28, "8"), (25, "9"), (29, "0")
        ]
        return pairs.map { SoundEffectHotkey(keyCode: $0.0, modifierMask: mask, keyLabel: $0.1) }
    }()

    /// Returns the next unused default scene hotkey in order `1..9, 0`, or `nil` if all 10 are taken.
    public static func nextAvailableSceneDefaultHotkey(usedHotkeys: [SoundEffectHotkey]) -> SoundEffectHotkey? {
        defaultSceneNumberHotkeys.first { candidate in
            !usedHotkeys.contains { $0.keyCode == candidate.keyCode && $0.modifierMask == candidate.modifierMask }
        }
    }
}

public enum HotkeyConflict: Equatable, Sendable {
    case builtIn(description: String)
    case scene(id: UUID, name: String)
    case soundEffect(id: UUID, name: String)
    case layer(id: UUID, name: String)

    public var isUserAssigned: Bool {
        switch self {
        case .builtIn: return false
        case .scene, .soundEffect, .layer: return true
        }
    }

    public var itemName: String {
        switch self {
        case .builtIn(let desc): return desc
        case .scene(_, let name): return "Scene \"\(name)\""
        case .soundEffect(_, let name): return "Sound Effect \"\(name)\""
        case .layer(_, let name): return "Layer \"\(name)\""
        }
    }

    public func warningMessage(for hotkey: SoundEffectHotkey) -> String {
        switch self {
        case .builtIn(let desc):
            return "\"\(hotkey.displayString)\" is reserved by built-in shortcut \"\(desc)\" and cannot be overridden."
        case .scene(_, let name):
            return "\"\(hotkey.displayString)\" is already associated with Scene \"\(name)\"."
        case .soundEffect(_, let name):
            return "\"\(hotkey.displayString)\" is already associated with Sound Effect \"\(name)\"."
        case .layer(_, let name):
            return "\"\(hotkey.displayString)\" is already associated with Layer \"\(name)\"."
        }
    }
}

/// 1-level folder for organizing Sound Effects inside a Profile.
/// Folders dragged from Finder store `sourceFolderName` and `sourceFolderBookmark`; folders created via `+ New Folder` remain virtual (`sourceFolderBookmark == nil`).
public struct SoundEffectFolder: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isExpanded: Bool
    public var sourceFolderName: String?
    public var sourceFolderBookmark: Data?

    public init(
        id: UUID = UUID(),
        name: String,
        isExpanded: Bool = true,
        sourceFolderName: String? = nil,
        sourceFolderBookmark: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.isExpanded = isExpanded
        self.sourceFolderName = sourceFolderName
        self.sourceFolderBookmark = sourceFolderBookmark
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, isExpanded, sourceFolderName, sourceFolderBookmark
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isExpanded = try c.decodeIfPresent(Bool.self, forKey: .isExpanded) ?? true
        sourceFolderName = try c.decodeIfPresent(String.self, forKey: .sourceFolderName)
        sourceFolderBookmark = try c.decodeIfPresent(Data.self, forKey: .sourceFolderBookmark)
    }

    public var isFinderLinked: Bool {
        sourceFolderBookmark != nil
    }
}

public struct SoundEffectItem: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var bookmark: Data
    /// Portable filename (e.g. "applause.wav") used for relinking and missing-sound reporting.
    public var originalFileName: String?
    /// `nil` = top-level sound; non-nil = inside a 1-level `SoundEffectFolder`.
    public var folderID: UUID?
    public var durationSeconds: TimeInterval
    public var trimStartSeconds: TimeInterval
    public var trimEndSeconds: TimeInterval
    /// Normalized playback level `0.0 ... 1.0` (`0%` to `100%`).
    public var volume: Float
    public var isMuted: Bool
    public var hotkey: SoundEffectHotkey?

    public init(
        id: UUID = UUID(),
        name: String,
        bookmark: Data,
        originalFileName: String? = nil,
        folderID: UUID? = nil,
        durationSeconds: TimeInterval,
        trimStartSeconds: TimeInterval = 0,
        trimEndSeconds: TimeInterval? = nil,
        volume: Float = 1.0,
        isMuted: Bool = false,
        hotkey: SoundEffectHotkey? = nil
    ) {
        let safeDuration = max(0.05, durationSeconds)
        let clampedRange = SoundTimecodeFormatter.clampTrimRange(
            start: trimStartSeconds,
            end: trimEndSeconds ?? safeDuration,
            duration: safeDuration,
            editingStart: true
        )
        self.id = id
        self.name = name
        self.bookmark = bookmark
        self.originalFileName = originalFileName
        self.folderID = folderID
        self.durationSeconds = safeDuration
        self.trimStartSeconds = clampedRange.start
        self.trimEndSeconds = clampedRange.end
        self.volume = max(0.0, min(1.0, volume))
        self.isMuted = isMuted
        self.hotkey = hotkey
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, bookmark, originalFileName, folderID
        case durationSeconds, trimStartSeconds, trimEndSeconds, volume, isMuted, hotkey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedDuration = max(0.05, try c.decode(TimeInterval.self, forKey: .durationSeconds))
        let rawStart = try c.decodeIfPresent(TimeInterval.self, forKey: .trimStartSeconds) ?? 0
        let rawEnd = try c.decodeIfPresent(TimeInterval.self, forKey: .trimEndSeconds) ?? decodedDuration
        let clamped = SoundTimecodeFormatter.clampTrimRange(
            start: rawStart,
            end: rawEnd,
            duration: decodedDuration,
            editingStart: true
        )
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        bookmark = try c.decode(Data.self, forKey: .bookmark)
        originalFileName = try c.decodeIfPresent(String.self, forKey: .originalFileName)
        folderID = try c.decodeIfPresent(UUID.self, forKey: .folderID)
        durationSeconds = decodedDuration
        trimStartSeconds = clamped.start
        trimEndSeconds = clamped.end
        volume = max(0.0, min(1.0, try c.decodeIfPresent(Float.self, forKey: .volume) ?? 1.0))
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        hotkey = try c.decodeIfPresent(SoundEffectHotkey.self, forKey: .hotkey)
    }

    /// Best-known filename for this sound effect (used for drag-export, relinking, and missing-sound warnings).
    public var expectedFileName: String {
        if let explicit = originalFileName?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if let fromBookmark = UploadQueueItem.filenameFromBookmark(bookmark), !fromBookmark.isEmpty {
            return fromBookmark
        }
        return name
    }
}

public enum SoundTimecodeFormatter {
    /// Formats a non-negative duration in seconds as `HH:MM:SS.mm` (Hours:Minutes:Seconds.centiseconds).
    public static func format(_ seconds: TimeInterval) -> String {
        let safe = max(0.0, seconds.isFinite ? seconds : 0.0)
        let totalCentiseconds = Int((safe * 100.0).rounded())
        let centiseconds = totalCentiseconds % 100
        let totalWholeSeconds = totalCentiseconds / 100
        let secs = totalWholeSeconds % 60
        let mins = (totalWholeSeconds / 60) % 60
        let hours = totalWholeSeconds / 3600
        return String(format: "%02d:%02d:%02d.%02d", hours, mins, secs, centiseconds)
    }

    /// Parses `HH:MM:SS.mm` (as well as `HH:MM:SS.mmm`, `MM:SS.mm`, or `SS.mm`) into `TimeInterval`.
    public static func parse(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("-") else { return nil }

        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }) else { return nil }

        guard let secondsPart = Double(parts.last!), secondsPart.isFinite, secondsPart >= 0 else {
            return nil
        }

        var hours = 0
        var minutes = 0
        if parts.count == 2 {
            guard let m = Int(parts[0]), m >= 0 else { return nil }
            minutes = m
        } else if parts.count == 3 {
            guard let h = Int(parts[0]), h >= 0,
                  let m = Int(parts[1]), m >= 0 else { return nil }
            hours = h
            minutes = m
        }

        return TimeInterval(hours * 3600 + minutes * 60) + secondsPart
    }

    /// Clamps `(start, end)` within `[0, duration]` while enforcing a minimum trim span.
    public static func clampTrimRange(
        start: TimeInterval,
        end: TimeInterval,
        duration: TimeInterval,
        editingStart: Bool,
        minimumGap: TimeInterval = 0.05
    ) -> (start: TimeInterval, end: TimeInterval) {
        let safeDuration = max(0.01, duration.isFinite ? duration : 0.05)
        let gap = min(minimumGap, safeDuration)

        if editingStart {
            let clampedEnd = max(gap, min(safeDuration, end))
            let clampedStart = max(0.0, min(clampedEnd - gap, start))
            return (clampedStart, clampedEnd)
        } else {
            let clampedStart = max(0.0, min(safeDuration - gap, start))
            let clampedEnd = max(clampedStart + gap, min(safeDuration, end))
            return (clampedStart, clampedEnd)
        }
    }
}

/// Frame-accurate `HH:MM:SS:ff` timecode formatter and stepper for the Movie Thumbnail Frame Picker.
public enum VideoFrameTimecodeFormatter {
    public static func sanitizedFPS(_ fps: Int) -> Int {
        max(1, min(240, fps))
    }

    public static func totalFrames(for seconds: TimeInterval, fps: Int) -> Int {
        let safeFPS = sanitizedFPS(fps)
        let safeSeconds = max(0.0, seconds.isFinite ? seconds : 0.0)
        return max(0, Int((safeSeconds * Double(safeFPS)).rounded()))
    }

    public static func seconds(forTotalFrames frameIndex: Int, fps: Int) -> TimeInterval {
        let safeFPS = sanitizedFPS(fps)
        return Double(max(0, frameIndex)) / Double(safeFPS)
    }

    /// Formats `totalFrames` at `fps` into `HH:MM:SS:ff`.
    public static func format(totalFrames: Int, fps: Int) -> String {
        let safeFPS = sanitizedFPS(fps)
        let clamped = max(0, totalFrames)
        let ff = clamped % safeFPS
        let totalSeconds = clamped / safeFPS
        let ss = totalSeconds % 60
        let mm = (totalSeconds / 60) % 60
        let hh = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
    }

    /// Parses `HH:MM:SS:ff` (or `MM:SS:ff` / `SS:ff` / `HH:MM:SS;ff`) into `totalFrames` at `fps`.
    public static func parse(_ raw: String, fps: Int) -> Int? {
        let safeFPS = sanitizedFPS(fps)
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ";", with: ":")
        guard !normalized.isEmpty, !normalized.contains("-") else { return nil }

        let parts = normalized.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...4).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }) else { return nil }

        var ints: [Int] = []
        for part in parts {
            guard let v = Int(part), v >= 0 else { return nil }
            ints.append(v)
        }

        let hh: Int
        let mm: Int
        let ss: Int
        let ff: Int
        switch ints.count {
        case 4:
            (hh, mm, ss, ff) = (ints[0], ints[1], ints[2], ints[3])
        case 3:
            (hh, mm, ss, ff) = (0, ints[0], ints[1], ints[2])
        case 2:
            (hh, mm, ss, ff) = (0, 0, ints[0], ints[1])
        default:
            (hh, mm, ss, ff) = (0, 0, 0, ints[0])
        }

        let totalSeconds = hh * 3600 + mm * 60 + ss
        return totalSeconds * safeFPS + ff
    }

    /// Steps `currentFrame` by `±1` frame (or `±10` frames when `shiftHeld == true`), clamped to `0...maxFrames`.
    public static func stepFrames(
        currentFrame: Int,
        up: Bool,
        shiftHeld: Bool,
        maxFrames: Int
    ) -> Int {
        let delta = (shiftHeld ? 10 : 1) * (up ? 1 : -1)
        let upper = max(0, maxFrames)
        return max(0, min(upper, currentFrame + delta))
    }
}
