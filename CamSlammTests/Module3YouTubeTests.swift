import Foundation
import os
import XCTest
@testable import CamSlamm

// MARK: - In-Memory Credential Storage & Mock URLProtocol

private final class InMemoryOAuthStorage: OAuthCredentialStorage {
    private let map = OSAllocatedUnfairLock<[UUID: OAuthCredentials]>(initialState: [:])

    func save(_ credentials: OAuthCredentials, forProfileID profileID: UUID) throws {
        map.withLock { $0[profileID] = credentials }
    }

    func load(forProfileID profileID: UUID) throws -> OAuthCredentials? {
        map.withLock { $0[profileID] }
    }

    func delete(forProfileID profileID: UUID) throws {
        _ = map.withLock { $0.removeValue(forKey: profileID) }
    }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlerLock = OSAllocatedUnfairLock<Handler?>(initialState: nil)

    static func setHandler(_ handler: Handler?) {
        handlerLock.withLock { $0 = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handlerLock.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Module 3 Tests

final class Module3YouTubeTests: XCTestCase {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeHTTPResponse(url: URL, statusCode: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }

    // MARK: - PKCE & OAuth Callback Parsing

    func testPKCEAndCallbackValidation() throws {
        let config = GoogleOAuthConfig(clientID: "12345-abc.apps.googleusercontent.com")
        XCTAssertEqual(config.callbackURLScheme, "com.googleusercontent.apps.12345-abc")
        XCTAssertEqual(config.redirectURI, "com.googleusercontent.apps.12345-abc:/oauth2redirect")

        let pkce = PKCEGenerator.generate()
        XCTAssertEqual(pkce.codeChallenge, PKCEGenerator.sha256Base64URL(pkce.codeVerifier))
        XCTAssertFalse(pkce.codeChallenge.contains("+"))
        XCTAssertFalse(pkce.codeChallenge.contains("/"))
        XCTAssertFalse(pkce.codeChallenge.contains("="))

        let manager = GoogleOAuthManager(config: config, credentialStorage: InMemoryOAuthStorage())
        let authURL = manager.buildAuthorizationURL(pkce: pkce)
        let query = URLComponents(url: authURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first(where: { $0.name == "code_challenge_method" })?.value, "S256")
        XCTAssertEqual(query.first(where: { $0.name == "state" })?.value, pkce.state)
        XCTAssertEqual(query.first(where: { $0.name == "access_type" })?.value, "offline")

        let goodCallback = URL(string: "\(config.redirectURI)?code=AUTH_CODE_99&state=\(pkce.state)")!
        let extracted = try GoogleOAuthManager.parseCallbackURL(goodCallback, expectedState: pkce.state)
        XCTAssertEqual(extracted, "AUTH_CODE_99")

        let hijackedCallback = URL(string: "\(config.redirectURI)?code=AUTH_CODE_99&state=WRONG_STATE")!
        XCTAssertThrowsError(try GoogleOAuthManager.parseCallbackURL(hijackedCallback, expectedState: pkce.state)) { error in
            XCTAssertEqual(error as? GoogleOAuthError, .stateMismatch)
        }

        let deniedCallback = URL(string: "\(config.redirectURI)?error=access_denied&state=\(pkce.state)")!
        XCTAssertThrowsError(try GoogleOAuthManager.parseCallbackURL(deniedCallback, expectedState: pkce.state)) { error in
            XCTAssertEqual(error as? GoogleOAuthError, .userCancelled)
            XCTAssertTrue(error.localizedDescription.contains("Test users"))
        }
    }

    @MainActor
    func testUnconfiguredClientIDPreflightThrowsCleanly() async {
        let placeholderConfig = GoogleOAuthConfig(clientID: "CONFIGURE_CLIENT_ID.apps.googleusercontent.com")
        let manager = GoogleOAuthManager(config: placeholderConfig, credentialStorage: InMemoryOAuthStorage())
        do {
            _ = try await manager.authorizeProfile(profileID: UUID())
            XCTFail("Expected missingClientConfiguration error")
        } catch {
            XCTAssertEqual(error as? GoogleOAuthError, .missingClientConfiguration)
        }
    }

    // MARK: - Token Exchange, Auto-Refresh & Brand Account Lookup

    func testOAuthTokenRefreshAndChannelLookup() async throws {
        let storage = InMemoryOAuthStorage()
        let profileID = UUID()

        // Seed an expired access token with a valid refresh token.
        try storage.save(
            OAuthCredentials(
                accessToken: "expired-token",
                refreshToken: "refresh-xyz",
                expiresAt: Date().addingTimeInterval(-300)
            ),
            forProfileID: profileID
        )

        MockURLProtocol.setHandler { request in
            let url = request.url!
            if url.path.contains("/token") {
                let json = #"{"access_token":"fresh-token-123","expires_in":3600,"token_type":"Bearer"}"#
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(json.utf8)
                )
            }
            if url.path.contains("/channels") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fresh-token-123")
                let json = #"{"items":[{"id":"UC_BRAND_777","snippet":{"title":"CamSlamm Brand Channel"}}]}"#
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockURLProtocol.setHandler(nil) }

        let config = GoogleOAuthConfig(clientID: "test-client.apps.googleusercontent.com")
        let oauth = GoogleOAuthManager(config: config, credentialStorage: storage, urlSession: makeMockSession())

        let token = try await oauth.validAccessToken(forProfileID: profileID)
        XCTAssertEqual(token, "fresh-token-123")

        // Verify refreshed credentials persisted and preserved refresh_token.
        let updatedCreds = try storage.load(forProfileID: profileID)
        XCTAssertEqual(updatedCreds?.accessToken, "fresh-token-123")
        XCTAssertEqual(updatedCreds?.refreshToken, "refresh-xyz")

        let channel = try await oauth.fetchAuthenticatedChannel(accessToken: token)
        XCTAssertEqual(channel.channelID, "UC_BRAND_777")
        XCTAssertEqual(channel.channelTitle, "CamSlamm Brand Channel")

        // Verify duplicate Brand Account detection across profiles.
        let otherProfile = Profile(
            name: "Existing Brand Profile",
            youtubeChannel: YouTubeChannelConfig(channelID: "UC_BRAND_777", channelTitle: "CamSlamm Brand Channel")
        )
        let conflict = GoogleOAuthManager.conflictingProfileName(
            forChannelID: "UC_BRAND_777",
            excludingProfileID: profileID,
            in: [otherProfile]
        )
        XCTAssertEqual(conflict, "Existing Brand Profile")
    }

    // MARK: - Quota Clock (Midnight Pacific Time)

    func testNextMidnightPacificCalculation() {
        let pacific = TimeZone(identifier: "America/Los_Angeles")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = pacific
        let sampleDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 15, minute: 30))!

        let nextReset = YouTubeQuotaClock.nextMidnightPacific(after: sampleDate)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: nextReset)
        XCTAssertEqual(comps.year, 2026)
        XCTAssertEqual(comps.month, 12)
        XCTAssertEqual(comps.day, 25)
        XCTAssertEqual(comps.hour, 0)
        XCTAssertEqual(comps.minute, 0)
        XCTAssertEqual(comps.second, 0)
    }

    // MARK: - Chunked Resumable Upload + Explicit Privacy + Thumbnail Attachment

    @MainActor
    func testUploadQueueManagerPerformsChunkedUploadAndAttachesThumbnail() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammYTTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create a 600 KB synthetic video file so 256 KB chunking exercises 3 chunks (256 KB + 256 KB + 88 KB).
        let videoURL = tempDir.appendingPathComponent("take1.mov")
        let totalSize = 600 * 1024
        try Data(repeating: 0x5A, count: totalSize).write(to: videoURL)

        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let thumbDir = try await store.thumbnailsDirectory()
        let thumbFilename = "thumb_take1.jpg"
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: thumbDir.appendingPathComponent(thumbFilename))

        let storage = InMemoryOAuthStorage()
        let profileID = UUID()
        try storage.save(
            OAuthCredentials(accessToken: "valid-token", refreshToken: "ref-1", expiresAt: Date().addingTimeInterval(3600)),
            forProfileID: profileID
        )

        let putChunkCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let sawExplicitPrivacy = OSAllocatedUnfairLock<Bool>(initialState: false)
        let sawThumbnailUpload = OSAllocatedUnfairLock<Bool>(initialState: false)

        MockURLProtocol.setHandler { request in
            let url = request.url!
            if request.httpMethod == "POST" && url.path.contains("/upload/youtube/v3/videos") {
                let body = Self.readBody(from: request)
                let bodyStr = String(data: body, encoding: .utf8) ?? ""
                if bodyStr.contains(#""privacyStatus":"unlisted""#) {
                    sawExplicitPrivacy.withLock { $0 = true }
                }
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Location": "https://upload.example.com/session/abc123"]
                )!
                return (resp, Data())
            }

            if request.httpMethod == "PUT" && url.absoluteString == "https://upload.example.com/session/abc123" {
                let range = request.value(forHTTPHeaderField: "Content-Range") ?? ""
                let chunkNum = putChunkCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if chunkNum == 1 {
                    XCTAssertEqual(range, "bytes 0-262143/\(totalSize)")
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 308,
                        httpVersion: nil,
                        headerFields: ["Range": "bytes=0-262143"]
                    )!
                    return (resp, Data())
                } else if chunkNum == 2 {
                    XCTAssertEqual(range, "bytes 262144-524287/\(totalSize)")
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 308,
                        httpVersion: nil,
                        headerFields: ["Range": "bytes=0-524287"]
                    )!
                    return (resp, Data())
                } else {
                    XCTAssertEqual(range, "bytes 524288-\(totalSize - 1)/\(totalSize)")
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (resp, Data(#"{"id":"YT_VID_999"}"#.utf8))
                }
            }

            if request.httpMethod == "POST" && url.path.contains("/thumbnails/set") {
                XCTAssertTrue(url.query?.contains("videoId=YT_VID_999") == true)
                sawThumbnailUpload.withLock { $0 = true }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
            }

            return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockURLProtocol.setHandler(nil) }

        let session = makeMockSession()
        let oauth = GoogleOAuthManager(
            config: GoogleOAuthConfig(clientID: "c.apps.googleusercontent.com"),
            credentialStorage: storage,
            urlSession: session
        )
        let uploader = YouTubeResumableUploader(urlSession: session, chunkSizeBytes: 256 * 1024)
        let queueManager = UploadQueueManager(store: store, oauthManager: oauth, uploader: uploader)

        let item = UploadQueueItem(
            profileID: profileID,
            videoFileBookmark: Data(videoURL.absoluteString.utf8),
            durationSeconds: 30,
            fileSizeBytes: Int64(totalSize),
            title: "My CamSlamm Video",
            description: "Description",
            tags: ["camslamm"],
            privacyStatus: .unlisted,
            categoryID: "22",
            localThumbnailFilename: thumbFilename,
            status: .draft
        )
        try await queueManager.enqueue(item)

        let completed = try await queueManager.uploadItem(id: item.id)
        XCTAssertEqual(completed.status, .uploaded)
        XCTAssertEqual(completed.uploadedVideoID, "YT_VID_999")
        XCTAssertTrue(completed.thumbnailAttached)
        XCTAssertTrue(sawExplicitPrivacy.withLock { $0 })
        XCTAssertTrue(sawThumbnailUpload.withLock { $0 })
        XCTAssertEqual(putChunkCount.withLock { $0 }, 3)
    }

    // MARK: - Resumable Byte-Offset Recovery & HTTP 403 Quota Exceeded Handling

    @MainActor
    func testResumeFromPersistedSessionURIAndQuotaExceededPause() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammResumeTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let videoURL = tempDir.appendingPathComponent("take2.mov")
        let totalSize = 400 * 1024
        try Data(repeating: 0x33, count: totalSize).write(to: videoURL)

        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let storage = InMemoryOAuthStorage()
        let profileID = UUID()
        try storage.save(
            OAuthCredentials(accessToken: "valid-token", refreshToken: "ref-2", expiresAt: Date().addingTimeInterval(3600)),
            forProfileID: profileID
        )

        // Part A: Simulate resuming an interrupted upload at byte 262144
        MockURLProtocol.setHandler { request in
            let url = request.url!
            let range = request.value(forHTTPHeaderField: "Content-Range") ?? ""
            if range == "bytes */\(totalSize)" {
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 308,
                    httpVersion: nil,
                    headerFields: ["Range": "bytes=0-262143"]
                )!
                return (resp, Data())
            }
            XCTAssertEqual(range, "bytes 262144-\(totalSize - 1)/\(totalSize)")
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"id":"YT_RESUMED_42"}"#.utf8)
            )
        }

        let session = makeMockSession()
        let oauth = GoogleOAuthManager(
            config: GoogleOAuthConfig(clientID: "c.apps.googleusercontent.com"),
            credentialStorage: storage,
            urlSession: session
        )
        let uploader = YouTubeResumableUploader(urlSession: session, chunkSizeBytes: 256 * 1024)
        let queueManager = UploadQueueManager(store: store, oauthManager: oauth, uploader: uploader)

        let interruptedItem = UploadQueueItem(
            profileID: profileID,
            videoFileBookmark: Data(videoURL.absoluteString.utf8),
            durationSeconds: 12,
            fileSizeBytes: Int64(totalSize),
            title: "Interrupted Upload",
            privacyStatus: .private,
            status: .failed,
            resumableSessionURI: "https://upload.example.com/session/persisted",
            bytesUploaded: 262_144
        )
        try await queueManager.enqueue(interruptedItem)
        let resumed = try await queueManager.uploadItem(id: interruptedItem.id)
        XCTAssertEqual(resumed.status, .uploaded)
        XCTAssertEqual(resumed.uploadedVideoID, "YT_RESUMED_42")

        // Part B: Simulate HTTP 403 quotaExceeded -> transitions to .waitingForQuota with nextRetryAfter
        MockURLProtocol.setHandler { request in
            let url = request.url!
            let errJSON = #"{"error":{"code":403,"message":"The request cannot be completed because you have exceeded your quota.","errors":[{"reason":"quotaExceeded","message":"Quota exceeded"}]}}"#
            return (
                HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!,
                Data(errJSON.utf8)
            )
        }
        defer { MockURLProtocol.setHandler(nil) }

        let quotaItem = UploadQueueItem(
            profileID: profileID,
            videoFileBookmark: Data(videoURL.absoluteString.utf8),
            durationSeconds: 15,
            fileSizeBytes: Int64(totalSize),
            title: "Quota Test Video",
            privacyStatus: .private,
            status: .draft
        )
        try await queueManager.enqueue(quotaItem)

        do {
            _ = try await queueManager.uploadItem(id: quotaItem.id)
            XCTFail("Expected quotaExceeded error")
        } catch let err as YouTubeUploadError {
            if case .quotaExceeded = err {
                // Expected
            } else {
                XCTFail("Unexpected YouTubeUploadError: \(err)")
            }
        }

        let storedItem = queueManager.items.first(where: { $0.id == quotaItem.id })
        XCTAssertEqual(storedItem?.status, .waitingForQuota)
        XCTAssertNotNil(storedItem?.nextRetryAfter)
        XCTAssertGreaterThan(storedItem?.nextRetryAfter ?? .distantPast, Date())
    }
}
