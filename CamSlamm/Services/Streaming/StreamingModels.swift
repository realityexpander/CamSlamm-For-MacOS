import CoreGraphics
import Foundation

// MARK: - Live Streaming Configuration & Status Models

public enum StreamPlatformPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case youtubeRTMPS = "YouTube Live (RTMPS)"
    case twitchRTMP = "Twitch"
    case facebookRTMPS = "Facebook Live"
    case custom = "Custom RTMP / RTMPS"

    public var id: String { rawValue }

    public var defaultServerURL: String {
        switch self {
        case .youtubeRTMPS: return "rtmps://a.rtmps.youtube.com/live2"
        case .twitchRTMP: return "rtmp://live.twitch.tv/app"
        case .facebookRTMPS: return "rtmps://live-api-s.facebook.com:443/rtmp"
        case .custom: return ""
        }
    }
}

public enum StreamQualityPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "Auto"
    case hd1080p = "HD (1080p)"
    case dataSaver720p = "Data Saver (720p)"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Recommended)"
        case .hd1080p: return "HD (1080p)"
        case .dataSaver720p: return "Data Saver (720p)"
        }
    }

    public struct EncodingProfile: Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let targetFPS: Int
        public let ceilingBitrateKbps: Int
        public let floorBitrateKbps: Int
        public let audioBitrateKbps: Int
        public let keyframeIntervalSeconds: Int

        public init(
            width: Int,
            height: Int,
            targetFPS: Int,
            ceilingBitrateKbps: Int,
            floorBitrateKbps: Int,
            audioBitrateKbps: Int,
            keyframeIntervalSeconds: Int = 2
        ) {
            self.width = width
            self.height = height
            self.targetFPS = targetFPS
            self.ceilingBitrateKbps = ceilingBitrateKbps
            self.floorBitrateKbps = floorBitrateKbps
            self.audioBitrateKbps = audioBitrateKbps
            self.keyframeIntervalSeconds = keyframeIntervalSeconds
        }
    }

    public func resolvedProfile(
        for outputResolution: VideoResolution,
        customVideoBitrateKbps: Int? = nil,
        audioBitrateKbps: Int = 160
    ) -> EncodingProfile {
        let px = outputResolution.pixelSize
        let isVertical = px.height > px.width
        let sourceFPS = max(24, Int(outputResolution.frameRate))
        let clampedAudio = max(96, min(256, audioBitrateKbps))

        let baseWidth: Int
        let baseHeight: Int
        let baseFPS: Int
        let defaultCeiling: Int
        let defaultFloor: Int

        switch self {
        case .auto:
            baseWidth = Int(px.width.rounded())
            baseHeight = Int(px.height.rounded())
            baseFPS = sourceFPS
            if max(baseWidth, baseHeight) >= 3840 {
                defaultCeiling = 14_000
                defaultFloor = 3_500
            } else if baseFPS >= 60 {
                defaultCeiling = 7_500
                defaultFloor = 1_500
            } else {
                defaultCeiling = 5_500
                defaultFloor = 1_200
            }
        case .hd1080p:
            baseWidth = isVertical ? 1080 : 1920
            baseHeight = isVertical ? 1920 : 1080
            baseFPS = min(sourceFPS, 60)
            defaultCeiling = baseFPS >= 60 ? 7_000 : 5_500
            defaultFloor = 1_500
        case .dataSaver720p:
            baseWidth = isVertical ? 720 : 1280
            baseHeight = isVertical ? 1280 : 720
            baseFPS = 30
            defaultCeiling = 2_800
            defaultFloor = 900
        }

        let ceiling = customVideoBitrateKbps.map { max(800, min(25_000, $0)) } ?? defaultCeiling
        let floor = min(defaultFloor, max(600, ceiling / 3))

        return EncodingProfile(
            width: max(2, baseWidth - (baseWidth % 2)),
            height: max(2, baseHeight - (baseHeight % 2)),
            targetFPS: baseFPS,
            ceilingBitrateKbps: ceiling,
            floorBitrateKbps: floor,
            audioBitrateKbps: clampedAudio,
            keyframeIntervalSeconds: 2
        )
    }
}

public enum StreamDestinationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case youtubeOneClick = "YouTube Live"
    case customRTMP = "RTMP / Custom"

    public var id: String { rawValue }
}

public struct StreamConfig: Codable, Equatable, Sendable {
    public var destinationMode: StreamDestinationMode
    public var youtubeLiveTitle: String
    public var youtubeLiveDescription: String
    public var youtubeLivePrivacy: YouTubePrivacyStatus
    public var platformPreset: StreamPlatformPreset
    public var serverURL: String
    public var qualityPreset: StreamQualityPreset
    public var recordLocalCopy: Bool
    public var customVideoBitrateKbps: Int?
    public var audioBitrateKbps: Int

    public init(
        destinationMode: StreamDestinationMode = .youtubeOneClick,
        youtubeLiveTitle: String = "",
        youtubeLiveDescription: String = "",
        youtubeLivePrivacy: YouTubePrivacyStatus = .unlisted,
        platformPreset: StreamPlatformPreset = .youtubeRTMPS,
        serverURL: String = StreamPlatformPreset.youtubeRTMPS.defaultServerURL,
        qualityPreset: StreamQualityPreset = .auto,
        recordLocalCopy: Bool = true,
        customVideoBitrateKbps: Int? = nil,
        audioBitrateKbps: Int = 160
    ) {
        self.destinationMode = destinationMode
        self.youtubeLiveTitle = youtubeLiveTitle
        self.youtubeLiveDescription = youtubeLiveDescription
        self.youtubeLivePrivacy = youtubeLivePrivacy
        self.platformPreset = platformPreset
        self.serverURL = serverURL
        self.qualityPreset = qualityPreset
        self.recordLocalCopy = recordLocalCopy
        self.customVideoBitrateKbps = customVideoBitrateKbps
        self.audioBitrateKbps = audioBitrateKbps
    }

    private enum CodingKeys: String, CodingKey {
        case destinationMode, youtubeLiveTitle, youtubeLiveDescription, youtubeLivePrivacy
        case platformPreset, serverURL, qualityPreset, recordLocalCopy
        case customVideoBitrateKbps, audioBitrateKbps
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        destinationMode = try c.decodeIfPresent(StreamDestinationMode.self, forKey: .destinationMode) ?? .youtubeOneClick
        youtubeLiveTitle = try c.decodeIfPresent(String.self, forKey: .youtubeLiveTitle) ?? ""
        youtubeLiveDescription = try c.decodeIfPresent(String.self, forKey: .youtubeLiveDescription) ?? ""
        youtubeLivePrivacy = try c.decodeIfPresent(YouTubePrivacyStatus.self, forKey: .youtubeLivePrivacy) ?? .unlisted
        platformPreset = try c.decodeIfPresent(StreamPlatformPreset.self, forKey: .platformPreset) ?? .youtubeRTMPS
        serverURL = try c.decodeIfPresent(String.self, forKey: .serverURL) ?? platformPreset.defaultServerURL
        qualityPreset = try c.decodeIfPresent(StreamQualityPreset.self, forKey: .qualityPreset) ?? .auto
        recordLocalCopy = try c.decodeIfPresent(Bool.self, forKey: .recordLocalCopy) ?? true
        customVideoBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .customVideoBitrateKbps)
        audioBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .audioBitrateKbps) ?? 160
    }
}

public enum StreamConnectionState: Equatable, Sendable {
    case idle
    case connecting
    case live
    case reconnecting(attempt: Int, maxAttempts: Int)
    case stopping
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .connecting, .live, .reconnecting, .stopping:
            return true
        case .idle, .failed:
            return false
        }
    }

    public var isLiveOrReconnecting: Bool {
        switch self {
        case .live, .reconnecting:
            return true
        case .idle, .connecting, .stopping, .failed:
            return false
        }
    }
}

public enum StreamHealthGrade: String, Equatable, Sendable {
    case good = "Good"
    case fair = "Fair"
    case poor = "Poor"
}

public struct StreamStatusSnapshot: Equatable, Sendable {
    public var state: StreamConnectionState
    public var health: StreamHealthGrade
    public var elapsedSeconds: TimeInterval
    public var currentVideoBitrateKbps: Int
    public var targetVideoBitrateKbps: Int
    public var effectiveFPS: Int
    public var droppedFrames: Int
    public var sentVideoFrames: Int
    public var sentAudioFrames: Int
    public var sendBufferBytes: Int
    public var estimatedRTTMs: Double
    public var isCoRecordingLocal: Bool
    public var concurrentViewers: Int?
    public var lastErrorMessage: String?

    public init(
        state: StreamConnectionState = .idle,
        health: StreamHealthGrade = .good,
        elapsedSeconds: TimeInterval = 0,
        currentVideoBitrateKbps: Int = 0,
        targetVideoBitrateKbps: Int = 0,
        effectiveFPS: Int = 30,
        droppedFrames: Int = 0,
        sentVideoFrames: Int = 0,
        sentAudioFrames: Int = 0,
        sendBufferBytes: Int = 0,
        estimatedRTTMs: Double = 0,
        isCoRecordingLocal: Bool = false,
        concurrentViewers: Int? = nil,
        lastErrorMessage: String? = nil
    ) {
        self.state = state
        self.health = health
        self.elapsedSeconds = elapsedSeconds
        self.currentVideoBitrateKbps = currentVideoBitrateKbps
        self.targetVideoBitrateKbps = targetVideoBitrateKbps
        self.effectiveFPS = effectiveFPS
        self.droppedFrames = droppedFrames
        self.sentVideoFrames = sentVideoFrames
        self.sentAudioFrames = sentAudioFrames
        self.sendBufferBytes = sendBufferBytes
        self.estimatedRTTMs = estimatedRTTMs
        self.isCoRecordingLocal = isCoRecordingLocal
        self.concurrentViewers = concurrentViewers
        self.lastErrorMessage = lastErrorMessage
    }

    public static let idle = StreamStatusSnapshot()
}

// MARK: - Pre-Stream Connection Speed Test Models

public struct StreamSpeedTestProgress: Equatable, Sendable {
    public var fractionCompleted: Double
    public var statusText: String
    public var liveUploadMbps: Double?
    public var measuredRTTMs: Double?

    public init(
        fractionCompleted: Double,
        statusText: String,
        liveUploadMbps: Double? = nil,
        measuredRTTMs: Double? = nil
    ) {
        self.fractionCompleted = max(0, min(1, fractionCompleted))
        self.statusText = statusText
        self.liveUploadMbps = liveUploadMbps
        self.measuredRTTMs = measuredRTTMs
    }
}

public struct StreamSpeedTestResult: Equatable, Sendable {
    public var uploadMbps: Double
    public var rttMs: Double
    public var jitterMs: Double
    public var grade: StreamHealthGrade
    public var recommendedQualityPreset: StreamQualityPreset
    public var recommendedResolutionLabel: String
    public var recommendedVideoBitrateKbps: Int
    public var summaryMessage: String
    public var detailMessage: String
    public var testedAt: Date

    public init(
        uploadMbps: Double,
        rttMs: Double,
        jitterMs: Double,
        grade: StreamHealthGrade,
        recommendedQualityPreset: StreamQualityPreset,
        recommendedResolutionLabel: String,
        recommendedVideoBitrateKbps: Int,
        summaryMessage: String,
        detailMessage: String,
        testedAt: Date = Date()
    ) {
        self.uploadMbps = uploadMbps
        self.rttMs = rttMs
        self.jitterMs = jitterMs
        self.grade = grade
        self.recommendedQualityPreset = recommendedQualityPreset
        self.recommendedResolutionLabel = recommendedResolutionLabel
        self.recommendedVideoBitrateKbps = recommendedVideoBitrateKbps
        self.summaryMessage = summaryMessage
        self.detailMessage = detailMessage
        self.testedAt = testedAt
    }
}

public enum LiveStreamError: LocalizedError, Equatable, Sendable {
    case invalidServerURL(String)
    case emptyStreamKey
    case alreadyStreaming
    case videoEncoderFailed(String)
    case audioEncoderFailed(String)
    case handshakeFailed(String)
    case publishRejected(String)
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL(let url):
            return "Invalid RTMP/RTMPS server URL: \(url)"
        case .emptyStreamKey:
            return "Please enter a Stream Key before going live."
        case .alreadyStreaming:
            return "A live stream is already running."
        case .videoEncoderFailed(let msg):
            return "Hardware H.264 encoder error: \(msg)"
        case .audioEncoderFailed(let msg):
            return "Hardware AAC encoder error: \(msg)"
        case .handshakeFailed(let msg):
            return "RTMP handshake failed: \(msg)"
        case .publishRejected(let msg):
            return "Streaming server rejected stream key: \(msg)"
        case .connectionFailed(let msg):
            return "Connection failed: \(msg)"
        }
    }
}
