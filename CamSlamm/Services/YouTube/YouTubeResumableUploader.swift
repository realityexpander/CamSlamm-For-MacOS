import Foundation

// MARK: - YouTube Quota Clock (Midnight Pacific Time)

public enum YouTubeQuotaClock {
    /// Computes the next midnight in `America/Los_Angeles` (Pacific Time), when all 3 YouTube Data API v3
    /// quota buckets reset (`videos.insert`, `search.list`, and the shared 10,000-unit pool).
    public static func nextMidnightPacific(after now: Date = Date()) -> Date {
        let pacific = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: startOfToday)
            ?? now.addingTimeInterval(24 * 3600)
    }
}

// MARK: - Upload Metadata & Errors

public struct YouTubeUploadMetadata: Sendable, Equatable {
    public let title: String
    public let description: String
    public let tags: [String]
    public let privacyStatus: YouTubePrivacyStatus
    public let categoryID: String
    public let publishAt: Date?

    public init(
        title: String,
        description: String,
        tags: [String],
        privacyStatus: YouTubePrivacyStatus,
        categoryID: String,
        publishAt: Date? = nil
    ) {
        self.title = title
        self.description = description
        self.tags = tags
        self.privacyStatus = privacyStatus
        self.categoryID = categoryID
        self.publishAt = publishAt
    }

    public static func iso8601PublishAt(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

public enum YouTubeUploadError: Error, Sendable, Equatable {
    case quotaExceeded(nextReset: Date, message: String)
    case uploadLimitExceeded(message: String)
    case unauthorized
    case sessionExpired
    case missingLocationHeader
    case invalidResponse
    case fileReadFailed(String)
    case httpError(Int, String)
}

public enum YouTubeResumeProbeResult: Sendable, Equatable {
    case resumeFrom(byteOffset: Int64)
    case alreadyCompleted(videoID: String)
    case sessionExpired
}

// MARK: - YouTube Error Payload Parser

public enum YouTubeAPIErrorParser {
    private struct ErrorEnvelope: Decodable {
        struct ErrorDetail: Decodable {
            struct Item: Decodable {
                let reason: String?
                let message: String?
            }
            let code: Int?
            let message: String?
            let errors: [Item]?
        }
        let error: ErrorDetail?
    }

    public static func parseError(
        statusCode: Int,
        data: Data,
        now: Date = Date()
    ) -> YouTubeUploadError {
        if statusCode == 401 {
            return .unauthorized
        }

        let decoded = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
        let message = decoded?.error?.message
            ?? String(data: data, encoding: .utf8)
            ?? "HTTP \(statusCode)"
        let reasons = Set(decoded?.error?.errors?.compactMap(\.reason) ?? [])

        if statusCode == 403 {
            if reasons.contains("quotaExceeded") || reasons.contains("dailyLimitExceeded") {
                return .quotaExceeded(
                    nextReset: YouTubeQuotaClock.nextMidnightPacific(after: now),
                    message: message
                )
            }
            if reasons.contains("uploadLimitExceeded") {
                return .uploadLimitExceeded(message: message)
            }
        }

        if statusCode == 404 || statusCode == 410 {
            return .sessionExpired
        }

        return .httpError(statusCode, message)
    }
}

// MARK: - YouTube Data API v3 Resumable Uploader

public final class YouTubeResumableUploader: Sendable {
    /// Default chunk size (8 MB — must be a multiple of 256 KB per YouTube resumable upload spec).
    public static let defaultChunkSizeBytes: Int = 8 * 1024 * 1024

    public let videosUploadEndpoint: URL
    public let thumbnailsUploadEndpoint: URL
    public let chunkSizeBytes: Int
    private let urlSession: URLSession

    public init(
        urlSession: URLSession = .shared,
        chunkSizeBytes: Int = defaultChunkSizeBytes,
        videosUploadEndpoint: URL = URL(string: "https://www.googleapis.com/upload/youtube/v3/videos")!,
        thumbnailsUploadEndpoint: URL = URL(string: "https://www.googleapis.com/upload/youtube/v3/thumbnails/set")!
    ) {
        self.urlSession = urlSession
        // Enforce minimum 256 KB granularity required by Google's resumable upload protocol.
        let minChunk = 256 * 1024
        self.chunkSizeBytes = max(minChunk, (chunkSizeBytes / minChunk) * minChunk)
        self.videosUploadEndpoint = videosUploadEndpoint
        self.thumbnailsUploadEndpoint = thumbnailsUploadEndpoint
    }

    /// Initiates a YouTube Data API v3 resumable upload session (`videos.insert`, 1 unit in the 100/day bucket).
    /// Always explicitly includes `status.privacyStatus` (since Nov 2, 2026, omitting it defaults to `public`).
    public func initiateResumableSession(
        accessToken: String,
        metadata: YouTubeUploadMetadata,
        fileSizeBytes: Int64,
        mimeType: String = "video/quicktime"
    ) async throws -> String {
        var components = URLComponents(url: videosUploadEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "uploadType", value: "resumable"),
            URLQueryItem(name: "part", value: "snippet,status")
        ]

        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue(String(fileSizeBytes), forHTTPHeaderField: "X-Upload-Content-Length")
        request.setValue(mimeType, forHTTPHeaderField: "X-Upload-Content-Type")

        let publishAtISO: String? = {
            guard metadata.privacyStatus == .scheduled else { return nil }
            let minFuture = Date().addingTimeInterval(60)
            let effective = max(minFuture, metadata.publishAt ?? minFuture)
            return YouTubeUploadMetadata.iso8601PublishAt(from: effective)
        }()

        let payload = VideoInsertPayload(
            snippet: .init(
                title: metadata.title,
                description: metadata.description,
                tags: metadata.tags,
                categoryId: metadata.categoryID
            ),
            status: .init(
                privacyStatus: metadata.privacyStatus.apiPrivacyValue,
                publishAt: publishAtISO
            )
        )
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw YouTubeUploadError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw YouTubeAPIErrorParser.parseError(statusCode: http.statusCode, data: data)
        }

        guard let location = http.value(forHTTPHeaderField: "Location"), !location.isEmpty else {
            throw YouTubeUploadError.missingLocationHeader
        }
        return location
    }

    /// Queries the server for the byte offset already received on a persisted resumable session URI.
    public func queryResumeOffset(
        sessionURI: String,
        totalBytes: Int64,
        accessToken: String
    ) async throws -> YouTubeResumeProbeResult {
        guard let url = URL(string: sessionURI) else {
            return .sessionExpired
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("bytes */\(totalBytes)", forHTTPHeaderField: "Content-Range")
        request.setValue("0", forHTTPHeaderField: "Content-Length")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw YouTubeUploadError.invalidResponse
        }

        switch http.statusCode {
        case 200, 201:
            let video = try JSONDecoder().decode(UploadedVideoResponse.self, from: data)
            return .alreadyCompleted(videoID: video.id)
        case 308:
            if let rangeHeader = http.value(forHTTPHeaderField: "Range"),
               let nextByte = Self.parseNextByteOffset(fromRangeHeader: rangeHeader) {
                return .resumeFrom(byteOffset: nextByte)
            }
            return .resumeFrom(byteOffset: 0)
        case 404, 410:
            return .sessionExpired
        default:
            throw YouTubeAPIErrorParser.parseError(statusCode: http.statusCode, data: data)
        }
    }

    /// Streams `fileURL` from `startOffset` in `chunkSizeBytes` slices using `PUT` + `Content-Range`,
    /// reporting persisted byte progress after each acknowledged chunk and returning the uploaded YouTube `videoID`.
    public func uploadFile(
        sessionURI: String,
        fileURL: URL,
        totalBytes: Int64,
        startOffset: Int64 = 0,
        mimeType: String = "video/quicktime",
        accessToken: String,
        onChunkProgress: (@Sendable (Int64, Int64) async -> Void)? = nil
    ) async throws -> String {
        guard let url = URL(string: sessionURI) else {
            throw YouTubeUploadError.sessionExpired
        }
        guard totalBytes > 0 else {
            throw YouTubeUploadError.fileReadFailed("File is empty.")
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw YouTubeUploadError.fileReadFailed(error.localizedDescription)
        }
        defer { try? handle.close() }

        var offset = max(0, min(startOffset, totalBytes))

        while offset < totalBytes {
            try Task.checkCancellation()
            let remaining = totalBytes - offset
            let bytesToRead = Int(min(Int64(chunkSizeBytes), remaining))

            let chunkData: Data
            do {
                try handle.seek(toOffset: UInt64(offset))
                guard let read = try handle.read(upToCount: bytesToRead), !read.isEmpty else {
                    throw YouTubeUploadError.fileReadFailed("Unexpected EOF at offset \(offset).")
                }
                chunkData = read
            } catch let uploadErr as YouTubeUploadError {
                throw uploadErr
            } catch {
                throw YouTubeUploadError.fileReadFailed(error.localizedDescription)
            }

            let endByte = offset + Int64(chunkData.count) - 1
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
            request.setValue("bytes \(offset)-\(endByte)/\(totalBytes)", forHTTPHeaderField: "Content-Range")

            let (data, response) = try await urlSession.upload(for: request, from: chunkData)
            guard let http = response as? HTTPURLResponse else {
                throw YouTubeUploadError.invalidResponse
            }

            switch http.statusCode {
            case 200, 201:
                let decoded = try JSONDecoder().decode(UploadedVideoResponse.self, from: data)
                await onChunkProgress?(totalBytes, totalBytes)
                return decoded.id

            case 308:
                if let rangeHeader = http.value(forHTTPHeaderField: "Range"),
                   let serverNext = Self.parseNextByteOffset(fromRangeHeader: rangeHeader) {
                    offset = serverNext
                } else {
                    offset = endByte + 1
                }
                await onChunkProgress?(offset, totalBytes)

            default:
                throw YouTubeAPIErrorParser.parseError(statusCode: http.statusCode, data: data)
            }
        }

        throw YouTubeUploadError.invalidResponse
    }

    /// Uploads a `1280x720` JPEG thumbnail (`< 2 MB`) to `POST /upload/youtube/v3/thumbnails/set` (50 quota units).
    public func uploadThumbnail(
        videoID: String,
        jpegData: Data,
        accessToken: String
    ) async throws {
        var components = URLComponents(url: thumbnailsUploadEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "videoId", value: videoID),
            URLQueryItem(name: "uploadType", value: "media")
        ]

        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await urlSession.upload(for: request, from: jpegData)
        guard let http = response as? HTTPURLResponse else {
            throw YouTubeUploadError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw YouTubeAPIErrorParser.parseError(statusCode: http.statusCode, data: data)
        }
    }

    /// Parses `Range: bytes=0-8388607` -> returns next byte offset `8388608`.
    public static func parseNextByteOffset(fromRangeHeader header: String) -> Int64? {
        let cleaned = header.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "bytes=", with: "")
        let parts = cleaned.split(separator: "-")
        guard parts.count == 2, let lastByte = Int64(parts[1]) else {
            return nil
        }
        return lastByte + 1
    }

    public static func mimeType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "mp4", "m4v":
            return "video/mp4"
        default:
            return "video/quicktime"
        }
    }
}

// MARK: - Wire DTOs

private struct VideoInsertPayload: Encodable {
    struct Snippet: Encodable {
        let title: String
        let description: String
        let tags: [String]
        let categoryId: String
    }

    struct Status: Encodable {
        let privacyStatus: String
        let publishAt: String?
    }

    let snippet: Snippet
    let status: Status
}

private struct UploadedVideoResponse: Decodable {
    let id: String
}
