import Foundation

// MARK: - Live Chat Models

public struct LiveChatMessage: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let authorName: String
    public let authorAvatarURL: String?
    public let messageText: String
    public let publishedAt: Date
    public let isOwner: Bool
    public let isModerator: Bool
    public let isSponsor: Bool
    public let isSuperChat: Bool
    public let superChatAmountDisplay: String?
    public let superChatAccentHex: String?

    public init(
        id: String,
        authorName: String,
        authorAvatarURL: String? = nil,
        messageText: String,
        publishedAt: Date = Date(),
        isOwner: Bool = false,
        isModerator: Bool = false,
        isSponsor: Bool = false,
        isSuperChat: Bool = false,
        superChatAmountDisplay: String? = nil,
        superChatAccentHex: String? = nil
    ) {
        self.id = id
        self.authorName = authorName
        self.authorAvatarURL = authorAvatarURL
        self.messageText = messageText
        self.publishedAt = publishedAt
        self.isOwner = isOwner
        self.isModerator = isModerator
        self.isSponsor = isSponsor
        self.isSuperChat = isSuperChat
        self.superChatAmountDisplay = superChatAmountDisplay
        self.superChatAccentHex = superChatAccentHex
    }

    public var roleBadgeLabel: String? {
        if isOwner { return "HOST" }
        if isModerator { return "MOD" }
        if isSponsor { return "MEMBER" }
        return nil
    }
}

public struct LiveChatPollResponse: Equatable, Sendable {
    public let messages: [LiveChatMessage]
    public let nextPageToken: String?
    public let pollingIntervalMillis: Int

    public init(
        messages: [LiveChatMessage],
        nextPageToken: String?,
        pollingIntervalMillis: Int
    ) {
        self.messages = messages
        self.nextPageToken = nextPageToken
        self.pollingIntervalMillis = max(2_000, min(15_000, pollingIntervalMillis))
    }
}

// MARK: - YouTube Live Chat API Extensions

extension YouTubeLiveService {
    /// Extracts a YouTube Video ID from a watch URL, `/live/` URL, `youtu.be/` short link, Studio URL, or raw 11-char ID.
    public static func extractVideoID(from rawInput: String) -> String? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Direct 11-character YouTube video ID
        let allowedIDChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        if trimmed.count == 11 && trimmed.unicodeScalars.allSatisfy({ allowedIDChars.contains($0) }) {
            return trimmed
        }

        guard let components = URLComponents(string: trimmed) else {
            return nil
        }

        // Standard watch?v=VIDEO_ID
        if let vParam = components.queryItems?.first(where: { $0.name == "v" })?.value, !vParam.isEmpty {
            return vParam
        }

        let host = (components.host ?? "").lowercased()
        let pathParts = components.path.split(separator: "/").map(String.init)

        // youtu.be/VIDEO_ID
        if host.contains("youtu.be"), let first = pathParts.first, !first.isEmpty {
            return first
        }

        // youtube.com/live/VIDEO_ID, /embed/VIDEO_ID, /shorts/VIDEO_ID, studio.youtube.com/video/VIDEO_ID/livestreaming
        for marker in ["live", "embed", "shorts", "video"] {
            if let idx = pathParts.firstIndex(of: marker), idx + 1 < pathParts.count {
                let candidate = pathParts[idx + 1]
                if !candidate.isEmpty {
                    return candidate
                }
            }
        }

        return nil
    }

    /// Polls `GET /youtube/v3/liveChat/messages` for new YouTube live chat messages, Super Chats, and Member events.
    public func fetchLiveChatMessages(
        accessToken: String,
        liveChatID: String,
        pageToken: String? = nil
    ) async throws -> LiveChatPollResponse {
        let encodedChatID = liveChatID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? liveChatID
        var path = "/liveChat/messages?liveChatId=\(encodedChatID)&part=id,snippet,authorDetails&maxResults=50"
        if let pageToken, !pageToken.isEmpty {
            let encodedToken = pageToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pageToken
            path += "&pageToken=\(encodedToken)"
        }

        let json = try await performLiveChatGET(path: path, accessToken: accessToken)
        let nextPageToken = json["nextPageToken"] as? String
        let pollingMs = (json["pollingIntervalMillis"] as? Int) ?? 4_000
        let rawItems = (json["items"] as? [[String: Any]]) ?? []

        let isoWithFraction = ISO8601DateFormatter()
        isoWithFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        var parsed: [LiveChatMessage] = []
        parsed.reserveCapacity(rawItems.count)

        for item in rawItems {
            guard let id = item["id"] as? String, !id.isEmpty,
                  let snippet = item["snippet"] as? [String: Any] else {
                continue
            }

            let author = item["authorDetails"] as? [String: Any]
            let authorName = (author?["displayName"] as? String) ?? "Viewer"
            let avatarURL = author?["profileImageUrl"] as? String
            let isOwner = (author?["isChatOwner"] as? Bool) ?? false
            let isModerator = (author?["isChatModerator"] as? Bool) ?? false
            let isSponsor = (author?["isChatSponsor"] as? Bool) ?? false

            let snippetType = (snippet["type"] as? String) ?? "textMessageEvent"
            var messageText = (snippet["displayMessage"] as? String) ?? ""
            var isSuperChat = false
            var superChatAmount: String? = nil
            var superChatHex: String? = nil

            if snippetType == "superChatEvent",
               let sc = snippet["superChatDetails"] as? [String: Any] {
                isSuperChat = true
                superChatAmount = sc["amountDisplayString"] as? String
                if let comment = sc["userComment"] as? String, !comment.isEmpty {
                    messageText = comment
                } else if messageText.isEmpty, let amt = superChatAmount {
                    messageText = "Sent a \(amt) Super Chat!"
                }
                let tier = (sc["tier"] as? Int) ?? 2
                superChatHex = Self.superChatAccentHex(forTier: tier)
            } else if snippetType == "superStickerEvent",
                      let ss = snippet["superStickerDetails"] as? [String: Any] {
                isSuperChat = true
                superChatAmount = ss["amountDisplayString"] as? String
                if messageText.isEmpty {
                    messageText = "Sent a \(superChatAmount ?? "") Super Sticker!"
                }
                let tier = (ss["tier"] as? Int) ?? 2
                superChatHex = Self.superChatAccentHex(forTier: tier)
            }

            guard !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            let publishedDate: Date
            if let publishedRaw = snippet["publishedAt"] as? String {
                publishedDate = isoWithFraction.date(from: publishedRaw)
                    ?? isoStandard.date(from: publishedRaw)
                    ?? Date()
            } else {
                publishedDate = Date()
            }

            parsed.append(
                LiveChatMessage(
                    id: id,
                    authorName: authorName,
                    authorAvatarURL: avatarURL,
                    messageText: messageText,
                    publishedAt: publishedDate,
                    isOwner: isOwner,
                    isModerator: isModerator,
                    isSponsor: isSponsor,
                    isSuperChat: isSuperChat,
                    superChatAmountDisplay: superChatAmount,
                    superChatAccentHex: superChatHex
                )
            )
        }

        return LiveChatPollResponse(
            messages: parsed,
            nextPageToken: nextPageToken,
            pollingIntervalMillis: pollingMs
        )
    }

    private static func superChatAccentHex(forTier tier: Int) -> String {
        switch tier {
        case 1: return "#1E88E5" // Blue
        case 2: return "#00B8D4" // Cyan
        case 3: return "#00BFA5" // Teal/Green
        case 4: return "#FFB300" // Gold
        case 5: return "#E65100" // Orange
        case 6: return "#E91E63" // Magenta
        default: return "#D00000" // Red
        }
    }
}
