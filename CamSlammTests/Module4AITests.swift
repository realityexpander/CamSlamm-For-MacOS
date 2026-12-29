import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import CamSlamm

// MARK: - Mocks

private final class InMemoryAPIKeyStorage: APIKeyStorage {
    private let keys = OSAllocatedUnfairLock<[AIImageProvider: String]>(initialState: [:])

    func loadAPIKey(for provider: AIImageProvider) throws -> String? {
        keys.withLock { $0[provider] }
    }

    func saveAPIKey(_ key: String, for provider: AIImageProvider) throws {
        keys.withLock { $0[provider] = key }
    }

    func deleteAPIKey(for provider: AIImageProvider) throws {
        _ = keys.withLock { $0.removeValue(forKey: provider) }
    }
}

private final class MockTranscriptionService: TranscriptionService {
    let resultText: String

    init(resultText: String) {
        self.resultText = resultText
    }

    func transcribe(mediaURL: URL, locale: Locale) async throws -> String {
        resultText
    }
}

private final class Module4MockURLProtocol: URLProtocol, @unchecked Sendable {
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

// MARK: - Module 4 Unit Tests

final class Module4AITests: XCTestCase {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Module4MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func makeSyntheticPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AIServiceError.imageEncodingFailed
        }

        ctx.setFillColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.95, green: 0.75, blue: 0.15, alpha: 1.0)
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))

        guard let cgImage = ctx.makeImage() else {
            throw AIServiceError.imageEncodingFailed
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw AIServiceError.imageEncodingFailed
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw AIServiceError.imageEncodingFailed
        }
        return data as Data
    }

    private static func imageDimensions(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (w, h)
    }

    // MARK: - ThumbnailImageProcessor (1280x720 JPEG < 2 MB)

    func testThumbnailImageProcessorCropsAndCompressesTo1280x720JPEG() throws {
        // Non-16:9 square source image -> must center-crop & scale to exact 1280x720 JPEG < 2 MB.
        let squarePNG = try Self.makeSyntheticPNG(width: 1600, height: 1600)
        let jpeg = try ThumbnailImageProcessor.processToYouTubeJPEG(rawImageData: squarePNG)

        XCTAssertGreaterThan(jpeg.count, 1_000)
        XCTAssertLessThan(jpeg.count, 2_000_000)
        // JPEG magic bytes FF D8
        XCTAssertEqual(jpeg[0], 0xFF)
        XCTAssertEqual(jpeg[1], 0xD8)

        let dims = Self.imageDimensions(of: jpeg)
        XCTAssertEqual(dims?.width, 1280)
        XCTAssertEqual(dims?.height, 720)
    }

    // MARK: - BYOKMetadataDrafter (Gemini & OpenAI + Condensation)

    func testMetadataDrafterGeminiAndOpenAIAndCondensation() async throws {
        // Long transcript condensation keeps start, middle, and end.
        let longTranscript = String(repeating: "A", count: 5_000)
            + String(repeating: "B", count: 5_000)
            + String(repeating: "C", count: 5_000)
        let condensed = BYOKMetadataDrafter.condenseTranscript(longTranscript, maxCharacters: 900)
        XCTAssertTrue(condensed.contains("A"))
        XCTAssertTrue(condensed.contains("B"))
        XCTAssertTrue(condensed.contains("C"))
        XCTAssertLessThan(condensed.count, 1_000)

        let keyStore = InMemoryAPIKeyStorage()
        try keyStore.saveAPIKey("gem-key-123", for: .gemini)
        try keyStore.saveAPIKey("oai-key-456", for: .openAI)

        Module4MockURLProtocol.setHandler { request in
            let url = request.url!
            if url.host?.contains("generativelanguage.googleapis.com") == true {
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "gem-key-123")
                let innerJSON = #"{"title":"Build Native Mac Video Apps","description":"In this episode we build CamSlamm.","tags":["macos","swift","youtube"],"thumbnailConcept":"BIG MAC STUDIO"}"#
                let escaped = innerJSON.replacingOccurrences(of: "\"", with: "\\\"")
                let body = #"{"candidates":[{"content":{"parts":[{"text":"\#(escaped)"}]}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            if url.host?.contains("api.openai.com") == true {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer oai-key-456")
                let innerJSON = #"```json\n{"title":"OpenAI Draft Title","description":"Summary from OpenAI.","tags":["swiftui","video"],"thumbnailConcept":"FAST WORKFLOW"}\n```"#
                let escaped = innerJSON.replacingOccurrences(of: "\"", with: "\\\"")
                let body = #"{"choices":[{"message":{"content":"\#(escaped)"}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { Module4MockURLProtocol.setHandler(nil) }

        let drafter = BYOKMetadataDrafter(apiKeyStorage: keyStore, urlSession: makeMockSession())
        let channel = YouTubeChannelConfig(
            channelID: "UC_DEMO",
            channelTitle: "CamSlamm Studio",
            defaultDescriptionFooter: "Subscribe for more Mac tutorials!"
        )

        let gemDraft = try await drafter.draftMetadata(
            fromTranscript: "Today we are building a native macOS video recorder.",
            provider: .gemini,
            channelConfig: channel
        )
        XCTAssertEqual(gemDraft.title, "Build Native Mac Video Apps")
        XCTAssertTrue(gemDraft.description.contains("Subscribe for more Mac tutorials!"))
        XCTAssertEqual(gemDraft.tags, ["macos", "swift", "youtube"])
        XCTAssertEqual(gemDraft.thumbnailConcept, "BIG MAC STUDIO")

        let oaiDraft = try await drafter.draftMetadata(
            fromTranscript: "Today we test OpenAI metadata drafting.",
            provider: .openAI,
            channelConfig: channel
        )
        XCTAssertEqual(oaiDraft.title, "OpenAI Draft Title")
        XCTAssertEqual(oaiDraft.thumbnailConcept, "FAST WORKFLOW")
    }

    // MARK: - AIThumbnailGenerator & UploadQueueManager End-to-End Integration

    @MainActor
    func testUploadQueueTranscribeDraftAndGenerateThumbnailWorkflow() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammMod4Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let videoURL = tempDir.appendingPathComponent("episode.mov")
        try Data([0x00, 0x01, 0x02]).write(to: videoURL)

        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let syntheticPNG = try Self.makeSyntheticPNG(width: 1536, height: 1024)
        let syntheticB64 = syntheticPNG.base64EncodedString()

        let keyStore = InMemoryAPIKeyStorage()
        try keyStore.saveAPIKey("gem-key-xyz", for: .gemini)

        Module4MockURLProtocol.setHandler { request in
            let url = request.url!
            if url.path.contains("gemini-2.5-flash:generateContent") {
                let innerJSON = #"{"title":"Zero-Server YouTube Studio","description":"Built with Swift 6.","tags":["camslamm","macos"],"thumbnailConcept":"ZERO SERVERS"}"#
                let escaped = innerJSON.replacingOccurrences(of: "\"", with: "\\\"")
                let body = #"{"candidates":[{"content":{"parts":[{"text":"\#(escaped)"}]}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            if url.path.contains("gemini-2.5-flash-image:generateContent") {
                let body = #"{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"\#(syntheticB64)"}}]}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { Module4MockURLProtocol.setHandler(nil) }

        let session = makeMockSession()
        let oauth = GoogleOAuthManager(config: GoogleOAuthConfig(clientID: "c.apps.googleusercontent.com"), urlSession: session)
        let queueManager = UploadQueueManager(store: store, oauthManager: oauth)

        let profile = Profile(
            name: "Main Channel",
            youtubeChannel: YouTubeChannelConfig(
                channelID: "UC_MAIN",
                channelTitle: "Main Channel",
                defaultDescriptionFooter: "Links in bio",
                thumbnailTemplate: ThumbnailTemplate(
                    isEnabled: true,
                    provider: .gemini,
                    stylePrompt: "Bold neon studio lighting",
                    captureFrameFromCamera: false,
                    maxTextWords: 3
                )
            )
        )

        let item = UploadQueueItem(
            profileID: profile.id,
            videoFileBookmark: Data(videoURL.absoluteString.utf8),
            durationSeconds: 60,
            fileSizeBytes: 1_000_000,
            title: "Untitled Recording",
            privacyStatus: .private,
            status: .draft
        )
        try await queueManager.enqueue(item)

        let drafter = BYOKMetadataDrafter(apiKeyStorage: keyStore, urlSession: session)
        let draftedItem = try await queueManager.transcribeAndDraftMetadata(
            itemID: item.id,
            profile: profile,
            transcriptionService: MockTranscriptionService(resultText: "Welcome to CamSlamm zero-server studio."),
            metadataDrafter: drafter
        )

        XCTAssertEqual(draftedItem.status, .draft)
        XCTAssertEqual(draftedItem.transcript, "Welcome to CamSlamm zero-server studio.")
        XCTAssertEqual(draftedItem.title, "Zero-Server YouTube Studio")
        XCTAssertEqual(draftedItem.thumbnailPromptConcept, "ZERO SERVERS")
        XCTAssertTrue(draftedItem.description.contains("Links in bio"))

        let thumbGenerator = AIThumbnailGenerator(apiKeyStorage: keyStore, urlSession: session)
        let withThumb = try await queueManager.generateThumbnail(
            itemID: item.id,
            profile: profile,
            thumbnailGenerator: thumbGenerator
        )

        XCTAssertEqual(withThumb.status, .draft)
        XCTAssertNotNil(withThumb.localThumbnailFilename)

        let thumbDir = try await store.thumbnailsDirectory()
        let savedThumbURL = thumbDir.appendingPathComponent(withThumb.localThumbnailFilename!)
        let savedData = try Data(contentsOf: savedThumbURL)
        let dims = Self.imageDimensions(of: savedData)
        XCTAssertEqual(dims?.width, 1280)
        XCTAssertEqual(dims?.height, 720)
        XCTAssertLessThan(savedData.count, 2_000_000)
    }

    // MARK: - Build 21: Single OpenAI Key Fix, Auto-Thumbnail Chain, Slug Title, Categories & HH:MM:SS:ff

    @MainActor
    func testOpenAISingleKeyAutoResolutionAutoThumbnailSlugAndFrameTimecode() async throws {
        // 1. LocalizedError descriptions instead of "(CamSlamm.AIServiceError error 0)"
        let missingErr = AIServiceError.missingAPIKey(.openAI)
        XCTAssertTrue(missingErr.localizedDescription.contains("OpenAI (ChatGPT)"))
        let jsonErr = AIServiceError.httpError(403, #"{"error":{"message":"Organization must be verified"}}"#)
        XCTAssertTrue(jsonErr.localizedDescription.contains("Organization must be verified"))

        // 2. HH:MM:SS:ff formatter, parser, and ↑/↓ (±1) + Shift+↑/↓ (±10) frame stepping
        XCTAssertEqual(VideoFrameTimecodeFormatter.format(totalFrames: 1875, fps: 30), "00:01:02:15")
        XCTAssertEqual(VideoFrameTimecodeFormatter.parse("00:01:02:15", fps: 30), 1875)
        XCTAssertEqual(
            VideoFrameTimecodeFormatter.stepFrames(currentFrame: 15, up: true, shiftHeld: false, maxFrames: 100),
            16
        )
        XCTAssertEqual(
            VideoFrameTimecodeFormatter.stepFrames(currentFrame: 15, up: true, shiftHeld: true, maxFrames: 100),
            25
        )
        XCTAssertEqual(
            VideoFrameTimecodeFormatter.stepFrames(currentFrame: 15, up: false, shiftHeld: false, maxFrames: 100),
            14
        )
        XCTAssertEqual(
            VideoFrameTimecodeFormatter.stepFrames(currentFrame: 15, up: false, shiftHeld: true, maxFrames: 100),
            5
        )
        XCTAssertEqual(
            VideoFrameTimecodeFormatter.stepFrames(currentFrame: 3, up: false, shiftHeld: true, maxFrames: 100),
            0
        )
        XCTAssertEqual(
            VideoFrameTimecodeFormatter.stepFrames(currentFrame: 96, up: true, shiftHeld: true, maxFrames: 100),
            100
        )

        // 3. Empty title slug fallback & YouTube categories + Default persistence
        let movieURL = URL(fileURLWithPath: "/tmp/CamSlamm_2026-12-28_ Demo.mov")
        XCTAssertEqual(
            UploadQueueManager.effectiveUploadTitle(userTitle: "   ", videoURL: movieURL, fallbackSlug: nil),
            "CamSlamm_2026-12-28_ Demo"
        )
        XCTAssertEqual(
            UploadQueueManager.effectiveUploadTitle(userTitle: "Custom Video Title", videoURL: movieURL, fallbackSlug: "Fallback"),
            "Custom Video Title"
        )
        XCTAssertEqual(YouTubeVideoCategory.name(forID: "22"), "People & Blogs")
        XCTAssertEqual(YouTubeVideoCategory.name(forID: "28"), "Science & Technology")

        // 4. Single OpenAI key auto-detection (no YouTubeChannelConfig needed) + gpt-image-1 -> dall-e-3 fallback
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild21Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localVideoURL = tempDir.appendingPathComponent("My_Channel_Episode_01.mov")
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: localVideoURL)

        let syntheticPNG = try Self.makeSyntheticPNG(width: 1792, height: 1024)
        let syntheticB64 = syntheticPNG.base64EncodedString()

        let keyStore = InMemoryAPIKeyStorage()
        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let state = AppState(store: store, startHardware: false, apiKeyStorage: keyStore)

        // 0 keys initially
        XCTAssertTrue(state.configuredAIProviders.isEmpty)
        XCTAssertNil(state.effectiveAIProvider())

        // Add ONLY OpenAI (ChatGPT) key -> automatically selected without needing Gemini
        try keyStore.saveAPIKey("sk-openai-only-999", for: .openAI)
        state.refreshConfiguredAIProviders()
        XCTAssertEqual(state.configuredAIProviders, [.openAI])
        XCTAssertEqual(state.effectiveAIProvider(), .openAI)

        // Add second key (Gemini) -> 2 keys available, preferredAIProvider switches cleanly
        try keyStore.saveAPIKey("gem-second-key", for: .gemini)
        state.refreshConfiguredAIProviders()
        XCTAssertEqual(state.configuredAIProviders.count, 2)
        state.setPreferredAIProvider(.openAI)
        XCTAssertEqual(state.effectiveAIProvider(), .openAI)

        // Set Default YouTube Category to Science & Technology ("28")
        state.setDefaultCategoryID("28")
        XCTAssertEqual(state.activeProfile.effectiveDefaultCategoryID, "28")

        // Remove Gemini key again to test pure single-key OpenAI end-to-end draft + thumbnail + dall-e-3 fallback
        try keyStore.deleteAPIKey(for: .gemini)
        state.refreshConfiguredAIProviders()
        XCTAssertEqual(state.configuredAIProviders, [.openAI])

        let openAIModelsCalled = OSAllocatedUnfairLock<[String]>(initialState: [])
        Module4MockURLProtocol.setHandler { request in
            let url = request.url!
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-openai-only-999")

            if url.path.contains("/v1/chat/completions") {
                let innerJSON = #"{"title":"Drafted With ChatGPT","description":"Full summary from transcript.","tags":["chatgpt","macos"],"thumbnailConcept":"AI STUDIO"}"#
                let escaped = innerJSON.replacingOccurrences(of: "\"", with: "\\\"")
                let body = #"{"choices":[{"message":{"content":"\#(escaped)"}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }

            if url.path.contains("/v1/images/generations") {
                let rawBody: Data = {
                    if let body = request.httpBody { return body }
                    guard let stream = request.httpBodyStream else { return Data() }
                    stream.open()
                    defer { stream.close() }
                    var out = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: buf.count)
                        if n > 0 { out.append(buf, count: n) } else { break }
                    }
                    return out
                }()
                let bodyJSON = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any]
                let model = (bodyJSON?["model"] as? String) ?? ""
                openAIModelsCalled.withLock { $0.append(model) }
                if model == "gpt-image-1" {
                    let err = #"{"error":{"message":"Your organization must be verified to use the model gpt-image-1"}}"#
                    return (HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!, Data(err.utf8))
                }
                let ok = #"{"data":[{"b64_json":"\#(syntheticB64)"}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(ok.utf8))
            }

            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { Module4MockURLProtocol.setHandler(nil) }

        var profile = state.activeProfile
        profile.autoGenerateThumbnailAfterTranscription = true
        state.activeProfile = profile

        let blankTitleItem = UploadQueueItem(
            profileID: profile.id,
            videoFileBookmark: Data(localVideoURL.absoluteString.utf8),
            sourceFilename: "My_Channel_Episode_01",
            durationSeconds: 45,
            fileSizeBytes: 500_000,
            title: "",
            categoryID: profile.effectiveDefaultCategoryID
        )
        XCTAssertEqual(blankTitleItem.title, "")
        XCTAssertEqual(blankTitleItem.sidebarDisplayTitle, "My_Channel_Episode_01")
        XCTAssertEqual(blankTitleItem.categoryID, "28")
        try await state.uploadQueueManager.enqueue(blankTitleItem)

        let mockSession = makeMockSession()
        let drafted = try await state.uploadQueueManager.transcribeAndDraftMetadata(
            itemID: blankTitleItem.id,
            profile: profile,
            providerOverride: state.effectiveAIProvider(for: profile),
            transcriptionService: MockTranscriptionService(resultText: "Testing single OpenAI key metadata and thumbnail."),
            metadataDrafter: BYOKMetadataDrafter(apiKeyStorage: keyStore, urlSession: mockSession)
        )
        XCTAssertEqual(drafted.title, "Drafted With ChatGPT")

        let withAutoThumb = try await state.uploadQueueManager.generateThumbnail(
            itemID: blankTitleItem.id,
            profile: profile,
            providerOverride: state.effectiveAIProvider(for: profile),
            thumbnailGenerator: AIThumbnailGenerator(apiKeyStorage: keyStore, urlSession: mockSession)
        )
        XCTAssertNotNil(withAutoThumb.localThumbnailFilename)
        XCTAssertEqual(openAIModelsCalled.withLock { $0 }, ["gpt-image-1", "dall-e-3"])

        // 5. Custom thumbnail image file / movie frame attachment via setThumbnailImageData
        let customFramePNG = try Self.makeSyntheticPNG(width: 1920, height: 1080)
        let updatedCustomThumb = try await state.uploadQueueManager.setThumbnailImageData(
            customFramePNG,
            forItemID: blankTitleItem.id
        )
        XCTAssertNotNil(updatedCustomThumb.localThumbnailFilename)
    }
}
