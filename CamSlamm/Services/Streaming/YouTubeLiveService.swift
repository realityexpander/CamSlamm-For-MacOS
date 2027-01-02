import Foundation

// MARK: - YouTube Live Streaming API v3 Models & Errors

public struct YouTubeLiveBroadcastSession: Equatable, Sendable {
    public let broadcastID: String
    public let streamID: String
    public let liveChatID: String?
    public let rtmpsURL: String
    public let streamKey: String
    public let title: String
    public let privacy: YouTubePrivacyStatus

    public var watchURL: URL? {
        URL(string: "https://youtube.com/watch?v=\(broadcastID)")
    }

    public init(
        broadcastID: String,
        streamID: String,
        liveChatID: String?,
        rtmpsURL: String,
        streamKey: String,
        title: String,
        privacy: YouTubePrivacyStatus
    ) {
        self.broadcastID = broadcastID
        self.streamID = streamID
        self.liveChatID = liveChatID
        self.rtmpsURL = rtmpsURL
        self.streamKey = streamKey
        self.title = title
        self.privacy = privacy
    }
}

public struct YouTubeLiveBroadcastStats: Equatable, Sendable {
    public let concurrentViewers: Int?
    public let activeLiveChatID: String?

    public init(concurrentViewers: Int?, activeLiveChatID: String?) {
        self.concurrentViewers = concurrentViewers
        self.activeLiveChatID = activeLiveChatID
    }
}

public enum YouTubeLiveError: LocalizedError, Equatable, Sendable {
    case notConnectedToYouTube
    case emptyBroadcastTitle
    case insufficientPermissions
    case liveStreamingNotEnabled
    case unauthorized
    case apiError(Int, String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .notConnectedToYouTube:
            return "No YouTube channel is connected to this Profile. Connect your YouTube account in Preferences → YouTube first."
        case .emptyBroadcastTitle:
            return "Please enter a Stream Title before going live on YouTube."
        case .insufficientPermissions:
            return "Your YouTube sign-in does not have Live Streaming permissions yet. Open Preferences → YouTube and reconnect your channel to grant Live Streaming access."
        case .liveStreamingNotEnabled:
            return "Live streaming is not enabled on this YouTube channel yet. Enable Live Streaming in YouTube Studio (YouTube requires a 24-hour activation period for first-time channels)."
        case .unauthorized:
            return "Your YouTube session expired. Please reconnect your YouTube channel in Preferences → YouTube."
        case .apiError(let code, let message):
            return "YouTube Live API error (HTTP \(code)): \(message)"
        case .invalidResponse(let detail):
            return "Unexpected response from YouTube Live API: \(detail)"
        }
    }
}

// MARK: - Testable HTTP Transport

public protocol YouTubeLiveHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionYouTubeLiveTransport: YouTubeLiveHTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw YouTubeLiveError.invalidResponse("Non-HTTP response")
        }
        return (data, http)
    }
}

// MARK: - YouTube Live Streaming API v3 Client

/// Handles One-Click YouTube Live broadcast creation, stream binding, live viewer count polling,
/// and broadcast completion using the Profile's OAuth 2.0 access token.
public final class YouTubeLiveService: Sendable {
    private let transport: any YouTubeLiveHTTPTransport
    private let baseURL: String

    public init(
        transport: any YouTubeLiveHTTPTransport = URLSessionYouTubeLiveTransport(),
        baseURL: String = "https://www.googleapis.com/youtube/v3"
    ) {
        self.transport = transport
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
    }

    /// Maps an `EncodingProfile` to valid YouTube Live `cdn.resolution` and `cdn.frameRate` values.
    public static func cdnFormat(for profile: StreamQualityPreset.EncodingProfile) -> (resolution: String, frameRate: String) {
        let longEdge = max(profile.width, profile.height)
        let resolution: String
        if longEdge >= 3840 {
            resolution = "2160p"
        } else if longEdge >= 2560 {
            resolution = "1440p"
        } else if longEdge >= 1920 {
            resolution = "1080p"
        } else {
            resolution = "720p"
        }
        let frameRate = profile.targetFPS >= 50 ? "60fps" : "30fps"
        return (resolution, frameRate)
    }

    /// Executes YouTube Live's 3-step One-Click setup:
    /// 1. `liveBroadcasts.insert` (autoStart + autoStop enabled so RTMP ingest starts the broadcast seamlessly)
    /// 2. `liveStreams.insert` (RTMP ingest with matched resolution & frame rate)
    /// 3. `liveBroadcasts.bind` (links broadcast to stream and returns the RTMPS URL + stream key)
    public func createAndBindBroadcast(
        accessToken: String,
        title: String,
        description: String,
        privacy: YouTubePrivacyStatus,
        encodingProfile: StreamQualityPreset.EncodingProfile
    ) async throws -> YouTubeLiveBroadcastSession {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            throw YouTubeLiveError.emptyBroadcastTitle
        }

        // Step 1: Create liveBroadcast
        let isoNow = Self.iso8601Timestamp(Date())
        let broadcastBody: [String: Any] = [
            "snippet": [
                "title": trimmedTitle,
                "description": description,
                "scheduledStartTime": isoNow
            ],
            "status": [
                "privacyStatus": privacy.apiPrivacyValue,
                "selfDeclaredMadeForKids": false
            ],
            "contentDetails": [
                "enableAutoStart": true,
                "enableAutoStop": true,
                "enableDvr": true,
                "monitorStream": [
                    "enableMonitorStream": false
                ]
            ]
        ]

        let broadcastJSON = try await postJSON(
            path: "/liveBroadcasts?part=snippet,status,contentDetails",
            accessToken: accessToken,
            body: broadcastBody
        )
        guard let broadcastID = broadcastJSON["id"] as? String, !broadcastID.isEmpty else {
            throw YouTubeLiveError.invalidResponse("Missing broadcast id from liveBroadcasts.insert")
        }
        let broadcastSnippet = broadcastJSON["snippet"] as? [String: Any]
        let liveChatID = broadcastSnippet?["liveChatId"] as? String

        // Step 2: Create liveStream
        let cdnFmt = Self.cdnFormat(for: encodingProfile)
        let streamBody: [String: Any] = [
            "snippet": [
                "title": "\(trimmedTitle) (CamSlamm Stream)"
            ],
            "cdn": [
                "frameRate": cdnFmt.frameRate,
                "ingestionType": "rtmp",
                "resolution": cdnFmt.resolution
            ]
        ]

        let streamJSON = try await postJSON(
            path: "/liveStreams?part=snippet,cdn",
            accessToken: accessToken,
            body: streamBody
        )
        guard let streamID = streamJSON["id"] as? String, !streamID.isEmpty else {
            throw YouTubeLiveError.invalidResponse("Missing stream id from liveStreams.insert")
        }
        guard let cdn = streamJSON["cdn"] as? [String: Any],
              let ingestion = cdn["ingestionInfo"] as? [String: Any],
              let streamKey = ingestion["streamName"] as? String, !streamKey.isEmpty else {
            throw YouTubeLiveError.invalidResponse("Missing cdn.ingestionInfo.streamName from liveStreams.insert")
        }

        // Prefer RTMPS ingestion URL when provided by YouTube; fall back to RTMP ingestionAddress.
        let rtmpsAddress = (ingestion["rtmpsIngestionAddress"] as? String)
            ?? (ingestion["ingestionAddress"] as? String)
            ?? StreamPlatformPreset.youtubeRTMPS.defaultServerURL

        // Step 3: Bind broadcast to stream
        let encodedBroadcastID = broadcastID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? broadcastID
        let encodedStreamID = streamID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? streamID
        _ = try await postJSON(
            path: "/liveBroadcasts/bind?id=\(encodedBroadcastID)&part=id,contentDetails&streamId=\(encodedStreamID)",
            accessToken: accessToken,
            body: nil
        )

        return YouTubeLiveBroadcastSession(
            broadcastID: broadcastID,
            streamID: streamID,
            liveChatID: liveChatID,
            rtmpsURL: rtmpsAddress,
            streamKey: streamKey,
            title: trimmedTitle,
            privacy: privacy
        )
    }

    /// Transitions a YouTube Live broadcast (e.g., `"complete"` when ending the stream).
    public func transitionBroadcast(
        accessToken: String,
        broadcastID: String,
        status: String = "complete"
    ) async throws {
        let encodedID = broadcastID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? broadcastID
        let encodedStatus = status.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? status
        _ = try await postJSON(
            path: "/liveBroadcasts/transition?broadcastStatus=\(encodedStatus)&id=\(encodedID)&part=status",
            accessToken: accessToken,
            body: nil
        )
    }

    /// Fetches live concurrent viewer count and active live chat ID for an ongoing YouTube broadcast.
    public func fetchLiveBroadcastStats(
        accessToken: String,
        broadcastID: String
    ) async throws -> YouTubeLiveBroadcastStats {
        let encodedID = broadcastID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? broadcastID
        let json = try await getJSON(
            path: "/videos?part=liveStreamingDetails&id=\(encodedID)",
            accessToken: accessToken
        )
        guard let items = json["items"] as? [[String: Any]],
              let first = items.first,
              let details = first["liveStreamingDetails"] as? [String: Any] else {
            return YouTubeLiveBroadcastStats(concurrentViewers: nil, activeLiveChatID: nil)
        }
        let viewers: Int?
        if let str = details["concurrentViewers"] as? String {
            viewers = Int(str)
        } else if let num = details["concurrentViewers"] as? Int {
            viewers = num
        } else {
            viewers = nil
        }
        let chatID = details["activeLiveChatId"] as? String
        return YouTubeLiveBroadcastStats(concurrentViewers: viewers, activeLiveChatID: chatID)
    }

    // MARK: - HTTP Helpers

    internal func performLiveChatGET(path: String, accessToken: String) async throws -> [String: Any] {
        try await getJSON(path: path, accessToken: accessToken)
    }

    private func getJSON(path: String, accessToken: String) async throws -> [String: Any] {
        guard let url = URL(string: baseURL + path) else {
            throw YouTubeLiveError.invalidResponse("Bad URL path: \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await performJSONRequest(request)
    }

    private func postJSON(path: String, accessToken: String, body: [String: Any]?) async throws -> [String: Any] {
        guard let url = URL(string: baseURL + path) else {
            throw YouTubeLiveError.invalidResponse("Bad URL path: \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try await performJSONRequest(request)
    }

    private func performJSONRequest(_ request: URLRequest) async throws -> [String: Any] {
        let (data, http) = try await transport.data(for: request)
        if http.statusCode == 401 {
            throw YouTubeLiveError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            throw Self.classifyAPIError(statusCode: http.statusCode, data: data)
        }
        guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YouTubeLiveError.invalidResponse("Response was not a JSON object")
        }
        return parsed
    }

    internal static func classifyAPIError(statusCode: Int, data: Data) -> YouTubeLiveError {
        let rawText = String(data: data, encoding: .utf8) ?? "HTTP \(statusCode)"
        var message = rawText
        var reason = ""

        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            if let msg = err["message"] as? String {
                message = msg
            }
            if let errors = err["errors"] as? [[String: Any]],
               let firstReason = errors.first?["reason"] as? String {
                reason = firstReason
            }
            if let details = err["details"] as? [[String: Any]] {
                for detail in details {
                    if let r = detail["reason"] as? String, !r.isEmpty {
                        reason = r
                    }
                }
            }
        }

        if statusCode == 403 {
            let combined = (reason + " " + message).lowercased()
            if combined.contains("livestreamingnotenabled") || combined.contains("live streaming is not enabled") {
                return .liveStreamingNotEnabled
            }
            if combined.contains("insufficient") || combined.contains("scope") || combined.contains("access_token_scope") {
                return .insufficientPermissions
            }
        }

        return .apiError(statusCode, message)
    }

    private static func iso8601Timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
