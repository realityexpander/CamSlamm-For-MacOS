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
    public var outputFolderBookmark: Data?
    public var youtubeChannel: YouTubeChannelConfig?
    public var autoTranscribeAfterRecording: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        resolution: VideoResolution = .fhd1080p60,
        codec: VideoCodec = .h264,
        container: RecordingContainer = .movFragmented,
        scenes: [Scene] = [],
        globalLayers: [VideoLayer] = [],
        cameraEffects: [String: CameraEffectConfig] = [:],
        outputFolderBookmark: Data? = nil,
        youtubeChannel: YouTubeChannelConfig? = nil,
        autoTranscribeAfterRecording: Bool = false
    ) {
        self.id = id
        self.name = name
        self.resolution = resolution
        self.codec = codec
        self.container = container
        self.scenes = scenes
        self.globalLayers = globalLayers
        self.cameraEffects = cameraEffects
        self.outputFolderBookmark = outputFolderBookmark
        self.youtubeChannel = youtubeChannel
        self.autoTranscribeAfterRecording = autoTranscribeAfterRecording
    }
}

public enum VideoResolution: String, Codable, CaseIterable, Sendable {
    case fhd1080p60 = "1080p60"
    case uhd4K30 = "4K30"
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

public struct Scene: Identifiable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var isLocked: Bool
    public var sourceMode: SceneSourceMode
    public var primaryCameraDeviceIDs: [String]
    public var primaryVideoBookmark: Data?
    public var layers: [VideoLayer]
    public var audioMix: [AudioSourceMixConfig]
    public var includeSystemAudio: Bool
    public var systemAudioGain: Float

    public init(
        id: UUID = UUID(),
        name: String,
        isLocked: Bool = false,
        sourceMode: SceneSourceMode = .camera,
        primaryCameraDeviceIDs: [String] = [],
        primaryVideoBookmark: Data? = nil,
        layers: [VideoLayer] = [],
        audioMix: [AudioSourceMixConfig] = [],
        includeSystemAudio: Bool = false,
        systemAudioGain: Float = 1.0
    ) {
        self.id = id
        self.name = name
        self.isLocked = isLocked
        self.sourceMode = sourceMode
        self.primaryCameraDeviceIDs = primaryCameraDeviceIDs
        self.primaryVideoBookmark = primaryVideoBookmark
        self.layers = layers
        self.audioMix = audioMix
        self.includeSystemAudio = includeSystemAudio
        self.systemAudioGain = systemAudioGain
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

public struct CameraEffectConfig: Codable, Hashable, Sendable {
    public var zoom: CGFloat
    public var panX: CGFloat
    public var panY: CGFloat
    public var cropTop: CGFloat
    public var cropBottom: CGFloat
    public var cropLeft: CGFloat
    public var cropRight: CGFloat
    public var isMirrored: Bool

    public init(
        zoom: CGFloat = 1.0,
        panX: CGFloat = 0.0,
        panY: CGFloat = 0.0,
        cropTop: CGFloat = 0.0,
        cropBottom: CGFloat = 0.0,
        cropLeft: CGFloat = 0.0,
        cropRight: CGFloat = 0.0,
        isMirrored: Bool = false
    ) {
        self.zoom = zoom
        self.panX = panX
        self.panY = panY
        self.cropTop = cropTop
        self.cropBottom = cropBottom
        self.cropLeft = cropLeft
        self.cropRight = cropRight
        self.isMirrored = isMirrored
    }
}

// MARK: - Layers, Styling & Transitions

public struct VideoLayer: Identifiable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var sourceType: SourceType
    public var frame: CGRect // Normalized (0.0 ... 1.0)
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

    public init(
        id: UUID = UUID(),
        name: String = "Layer",
        sourceType: SourceType,
        frame: CGRect = CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3),
        zIndex: Int = 0,
        isVisible: Bool = true,
        isLocked: Bool = false,
        opacity: CGFloat = 1.0,
        cornerRadius: CGFloat = 0.0,
        rotationDegrees: CGFloat = 0.0,
        borderWidth: CGFloat = 0.0,
        borderColorHex: String? = nil,
        enterTransition: LayerTransition = .fade(duration: 0.25, easing: .easeOut),
        exitTransition: LayerTransition = .fade(duration: 0.25, easing: .easeIn)
    ) {
        self.id = id
        self.name = name
        self.sourceType = sourceType
        self.frame = frame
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
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, sourceType, frame, zIndex, isVisible, isLocked
        case opacity, cornerRadius, rotationDegrees, borderWidth, borderColorHex
        case enterTransition, exitTransition
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        sourceType = try c.decode(SourceType.self, forKey: .sourceType)
        frame = try c.decode(CGRect.self, forKey: .frame)
        zIndex = try c.decode(Int.self, forKey: .zIndex)
        isVisible = try c.decode(Bool.self, forKey: .isVisible)
        isLocked = try c.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
        opacity = try c.decode(CGFloat.self, forKey: .opacity)
        cornerRadius = try c.decode(CGFloat.self, forKey: .cornerRadius)
        rotationDegrees = try c.decode(CGFloat.self, forKey: .rotationDegrees)
        borderWidth = try c.decode(CGFloat.self, forKey: .borderWidth)
        borderColorHex = try c.decodeIfPresent(String.self, forKey: .borderColorHex)
        enterTransition = try c.decode(LayerTransition.self, forKey: .enterTransition)
        exitTransition = try c.decode(LayerTransition.self, forKey: .exitTransition)
    }
}

public enum SourceType: Codable, Hashable, Sendable {
    case camera(deviceID: String)
    case screenShare(displayHint: String?)
    case image(bookmark: Data)
    case video(bookmark: Data, options: VideoPlaybackOptions)
    case text(content: String, style: TextOverlayStyle)
    case shape(fillColorHex: String)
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

    public init(
        fontName: String = "HelveticaNeue-Bold",
        fontSize: CGFloat = 48,
        textColorHex: String = "#FFFFFF",
        backgroundColorHex: String? = "#000000AA",
        horizontalPadding: CGFloat = 20,
        verticalPadding: CGFloat = 10,
        alignment: TextAlignmentOption = .leading,
        isLowerThird: Bool = false
    ) {
        self.fontName = fontName
        self.fontSize = fontSize
        self.textColorHex = textColorHex
        self.backgroundColorHex = backgroundColorHex
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.alignment = alignment
        self.isLowerThird = isLowerThird
    }
}

public enum TransitionEasing: String, Codable, CaseIterable, Sendable {
    case linear, easeIn, easeOut, easeInOut
}

public enum SlideEdge: String, Codable, CaseIterable, Sendable {
    case left, right, top, bottom
}

public enum LayerTransition: Codable, Hashable, Sendable {
    case none
    case fade(duration: TimeInterval, easing: TransitionEasing = .easeOut)
    case slide(edge: SlideEdge, duration: TimeInterval, easing: TransitionEasing = .easeOut)
    case slideAndFade(edge: SlideEdge, duration: TimeInterval, easing: TransitionEasing = .easeOut)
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

public enum AIImageProvider: String, Codable, CaseIterable, Sendable {
    case gemini = "Gemini"
    case openAI = "ChatGPT"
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

public struct UploadQueueItem: Identifiable, Codable, Sendable {
    public var id: UUID
    public var profileID: UUID
    public var createdAt: Date
    public var videoFileBookmark: Data
    public var durationSeconds: TimeInterval
    public var fileSizeBytes: Int64

    public var title: String
    public var description: String
    public var tags: [String]
    public var privacyStatus: YouTubePrivacyStatus
    public var categoryID: String

    public var transcript: String?
    public var thumbnailPromptConcept: String?
    public var localThumbnailFilename: String?
    public var cameraFrameFilename: String?

    public var status: UploadItemStatus
    public var resumableSessionURI: String?
    public var bytesUploaded: Int64
    public var uploadedVideoID: String?
    public var thumbnailAttached: Bool
    public var lastError: String?
    public var nextRetryAfter: Date?

    public init(
        id: UUID = UUID(),
        profileID: UUID,
        createdAt: Date = Date(),
        videoFileBookmark: Data,
        durationSeconds: TimeInterval,
        fileSizeBytes: Int64,
        title: String,
        description: String = "",
        tags: [String] = [],
        privacyStatus: YouTubePrivacyStatus = .private,
        categoryID: String = "22",
        transcript: String? = nil,
        thumbnailPromptConcept: String? = nil,
        localThumbnailFilename: String? = nil,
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
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
        self.title = title
        self.description = description
        self.tags = tags
        self.privacyStatus = privacyStatus
        self.categoryID = categoryID
        self.transcript = transcript
        self.thumbnailPromptConcept = thumbnailPromptConcept
        self.localThumbnailFilename = localThumbnailFilename
        self.cameraFrameFilename = cameraFrameFilename
        self.status = status
        self.resumableSessionURI = resumableSessionURI
        self.bytesUploaded = bytesUploaded
        self.uploadedVideoID = uploadedVideoID
        self.thumbnailAttached = thumbnailAttached
        self.lastError = lastError
        self.nextRetryAfter = nextRetryAfter
    }
}
