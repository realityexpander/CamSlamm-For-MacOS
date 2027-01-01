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
            if url.path.contains("\(BYOKMetadataDrafter.defaultGeminiModel):generateContent") {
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

    // MARK: - Build 22: AI Thumbnail Prompt Images (1..10, <= 1280x720), Presets, Missing Files & Multimodal APIs

    private static func drainRequestBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n > 0 {
                out.append(buf, count: n)
            } else {
                break
            }
        }
        return out
    }

    @MainActor
    func testThumbnailPromptPresetsDimensionValidationMissingImagesAndMultiImageAPIs() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild22Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Prompt image dimension validation: <= 1280x1280 succeeds; > 1280 width or > 1280 height throws
        let valid1280x1280 = try Self.makeSyntheticPNG(width: 1280, height: 1280)
        let valid640x360 = try Self.makeSyntheticPNG(width: 640, height: 360)
        let tooWide1281x720 = try Self.makeSyntheticPNG(width: 1281, height: 720)
        let tooTall1280x1281 = try Self.makeSyntheticPNG(width: 1280, height: 1281)

        let dimsMax = try ThumbnailImageProcessor.validatePromptImageDimensions(data: valid1280x1280, filename: "exact.png")
        XCTAssertEqual(dimsMax.width, 1280)
        XCTAssertEqual(dimsMax.height, 1280)

        XCTAssertThrowsError(
            try ThumbnailImageProcessor.validatePromptImageDimensions(data: tooWide1281x720, filename: "wide.png")
        ) { error in
            XCTAssertEqual(
                error as? ThumbnailPresetError,
                .imageExceedsMaxDimensions(filename: "wide.png", width: 1281, height: 720)
            )
        }
        XCTAssertThrowsError(
            try ThumbnailImageProcessor.validatePromptImageDimensions(data: tooTall1280x1281, filename: "tall.png")
        ) { error in
            XCTAssertEqual(
                error as? ThumbnailPresetError,
                .imageExceedsMaxDimensions(filename: "tall.png", width: 1280, height: 1281)
            )
        }

        let img1URL = tempDir.appendingPathComponent("host_portrait.png")
        let img2URL = tempDir.appendingPathComponent("brand_badge.png")
        let oversizedURL = tempDir.appendingPathComponent("oversized_4k.png")
        try valid1280x1280.write(to: img1URL)
        try valid640x360.write(to: img2URL)
        try tooWide1281x720.write(to: oversizedURL)

        let ref1 = try AppState.makeValidatedPromptImageRef(from: img1URL)
        let ref2 = try AppState.makeValidatedPromptImageRef(from: img2URL)
        XCTAssertTrue(ref1.existsOnDisk)
        XCTAssertTrue(ref2.existsOnDisk)
        XCTAssertThrowsError(try AppState.makeValidatedPromptImageRef(from: oversizedURL))

        // 2. Unique preset save, duplicate/empty validation, JSONStore persistence & delete
        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let keyStore = InMemoryAPIKeyStorage()
        try keyStore.saveAPIKey("gem-multi-key", for: .gemini)
        try keyStore.saveAPIKey("sk-oai-multi-key", for: .openAI)

        let state = AppState(store: store, startHardware: false, apiKeyStorage: keyStore)
        state.refreshConfiguredAIProviders()

        XCTAssertThrowsError(
            try state.saveThumbnailPreset(name: "   ", promptDescription: "Desc", images: [ref1])
        ) { error in
            XCTAssertEqual(error as? ThumbnailPresetError, .emptyName)
        }

        let savedPreset = try state.saveThumbnailPreset(
            name: "My Favorite Preset",
            promptDescription: "Feature presenter from Image 1 on the left and badge from Image 2 in top-right.",
            images: [ref1, ref2]
        )
        XCTAssertEqual(state.thumbnailPromptPresets.count, 1)
        XCTAssertEqual(savedPreset.images.count, 2)

        // Case-insensitive duplicate name must throw
        XCTAssertThrowsError(
            try state.saveThumbnailPreset(name: "  my favorite preset ", promptDescription: "Other", images: [])
        ) { error in
            XCTAssertEqual(error as? ThumbnailPresetError, .duplicateName("my favorite preset"))
        }

        // Persist & reload into a fresh AppState
        try await store.saveThumbnailPresets(state.thumbnailPromptPresets)
        let reloadedState = AppState(store: store, startHardware: false, apiKeyStorage: keyStore)
        await reloadedState.loadThumbnailPresets()
        XCTAssertEqual(reloadedState.thumbnailPromptPresets.map(\.name), ["My Favorite Preset"])
        XCTAssertEqual(reloadedState.thumbnailPromptPresets.first?.images.count, 2)

        // 3. End-to-end multi-image thumbnail generation against BOTH Gemini and OpenAI
        let videoURL = tempDir.appendingPathComponent("multi_image_demo.mov")
        try Data([0x00, 0x01, 0x02]).write(to: videoURL)
        let outputPNG = try Self.makeSyntheticPNG(width: 1536, height: 1024)
        let outputB64 = outputPNG.base64EncodedString()

        let geminiSawLabels = OSAllocatedUnfairLock<Bool>(initialState: false)
        let openAISawMultipartImages = OSAllocatedUnfairLock<Bool>(initialState: false)

        Module4MockURLProtocol.setHandler { request in
            let url = request.url!
            let rawBody = Self.drainRequestBody(request)
            let bodyString = String(data: rawBody, encoding: .utf8) ?? String(decoding: rawBody, as: UTF8.self)

            if url.path.contains("gemini-2.5-flash-image:generateContent") {
                if bodyString.contains("Image 1:") &&
                   bodyString.contains("Image 2:") &&
                   bodyString.contains("Feature presenter from Image 1") {
                    geminiSawLabels.withLock { $0 = true }
                }
                let resp = #"{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"\#(outputB64)"}}]}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(resp.utf8))
            }

            if url.path.contains("/v1/images/edits") {
                let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
                if contentType.hasPrefix("multipart/form-data; boundary=") &&
                   bodyString.contains("name=\"image[]\"; filename=\"image_1.png\"") &&
                   bodyString.contains("name=\"image[]\"; filename=\"image_2.png\"") &&
                   bodyString.contains("Feature presenter from Image 1") {
                    openAISawMultipartImages.withLock { $0 = true }
                }
                let resp = #"{"data":[{"b64_json":"\#(outputB64)"}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(resp.utf8))
            }

            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { Module4MockURLProtocol.setHandler(nil) }

        let queueItem = UploadQueueItem(
            profileID: state.activeProfile.id,
            videoFileBookmark: Data(videoURL.absoluteString.utf8),
            sourceFilename: "multi_image_demo",
            durationSeconds: 30,
            fileSizeBytes: 250_000,
            title: "Studio Setup Tour",
            thumbnailPromptDescription: savedPreset.promptDescription,
            thumbnailPromptImages: savedPreset.images,
            selectedThumbnailPresetID: savedPreset.id
        )
        try await state.uploadQueueManager.enqueue(queueItem)

        let mockSession = makeMockSession()
        let generator = AIThumbnailGenerator(apiKeyStorage: keyStore, urlSession: mockSession)

        // Run with Gemini
        _ = try await state.uploadQueueManager.generateThumbnail(
            itemID: queueItem.id,
            profile: state.activeProfile,
            providerOverride: .gemini,
            thumbnailGenerator: generator
        )
        XCTAssertTrue(geminiSawLabels.withLock { $0 })

        // Run with OpenAI (/v1/images/edits multipart)
        let afterOpenAI = try await state.uploadQueueManager.generateThumbnail(
            itemID: queueItem.id,
            profile: state.activeProfile,
            providerOverride: .openAI,
            thumbnailGenerator: generator
        )
        XCTAssertTrue(openAISawMultipartImages.withLock { $0 })
        XCTAssertNotNil(afterOpenAI.localThumbnailFilename)

        // 4. Deleting a referenced image file marks it missing while preserving oldFilename, and deleteThumbnailPreset removes preset
        try FileManager.default.removeItem(at: img2URL)
        XCTAssertFalse(ref2.existsOnDisk)
        XCTAssertNil(ref2.loadImageData())
        XCTAssertEqual(ref2.oldFilename, "brand_badge.png")

        state.deleteThumbnailPreset(id: savedPreset.id)
        XCTAssertTrue(state.thumbnailPromptPresets.isEmpty)
    }

    // MARK: - Build 23: Variations (1..5), Click-to-Save Thumbnail, Default Privacy, Recorded-Ago & Cancel Upload

    @MainActor
    func testThumbnailVariationsDownloadDefaultPrivacyRecordedAgoAndUploadCancel() async throws {
        // 1. Recorded-ago formatting
        let now = Date(timeIntervalSince1970: 1_700_005_000)
        let recordedAt = now.addingTimeInterval(-(3600 + 60 + 5)) // 1 hr, 1 min, 5 sec ago
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 12_500_000, createdAt: recordedAt, now: now),
            "12.5 MB • Rec 1 hr 1 min ago"
        )

        // 2. Sanitized <title_or_slug>_thumb.jpg naming
        let sampleVideoURL = URL(fileURLWithPath: "/tmp/Rec_2026_Demo.mov")
        XCTAssertEqual(
            UploadQueueManager.sanitizedThumbnailFilename(userTitle: "My: Best/Episode", videoURL: sampleVideoURL, fallbackSlug: nil),
            "My_ Best_Episode_thumb.jpg"
        )
        XCTAssertEqual(
            UploadQueueManager.sanitizedThumbnailFilename(userTitle: "   ", videoURL: sampleVideoURL, fallbackSlug: nil),
            "Rec_2026_Demo_thumb.jpg"
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild23Test-\(UUID().uuidString)", isDirectory: true)
        let recordingsDir = tempDir.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let videoURL = recordingsDir.appendingPathComponent("Studio_Session_09.mov")
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: videoURL)

        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let keyStore = InMemoryAPIKeyStorage()
        try keyStore.saveAPIKey("gem-var-key", for: .gemini)

        let state = AppState(store: store, startHardware: false, apiKeyStorage: keyStore)
        state.refreshConfiguredAIProviders()

        // 3. Default Privacy setting per profile
        state.setDefaultPrivacyStatus(.unlisted)
        XCTAssertEqual(state.activeProfile.effectiveDefaultPrivacyStatus, .unlisted)

        // 4. Generate 3 thumbnail variations & click one to save <Title>_thumb.jpg (1280x720) in recordingsDir
        let syntheticPNG = try Self.makeSyntheticPNG(width: 1920, height: 1080)
        let syntheticB64 = syntheticPNG.base64EncodedString()
        let callCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        Module4MockURLProtocol.setHandler { request in
            let url = request.url!
            if url.path.contains("gemini-2.5-flash-image:generateContent") {
                callCount.withLock { $0 += 1 }
                let resp = #"{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"\#(syntheticB64)"}}]}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(resp.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { Module4MockURLProtocol.setHandler(nil) }

        let item = UploadQueueItem(
            profileID: state.activeProfile.id,
            videoFileBookmark: Data(videoURL.absoluteString.utf8),
            sourceFilename: "Studio_Session_09",
            durationSeconds: 120,
            fileSizeBytes: 8_400_000,
            title: "",
            privacyStatus: state.activeProfile.effectiveDefaultPrivacyStatus
        )
        try await state.uploadQueueManager.enqueue(item)

        let generator = AIThumbnailGenerator(apiKeyStorage: keyStore, urlSession: makeMockSession())
        let generated = try await state.uploadQueueManager.generateThumbnail(
            itemID: item.id,
            profile: state.activeProfile,
            variationCount: 3,
            providerOverride: .gemini,
            thumbnailGenerator: generator
        )
        XCTAssertEqual(callCount.withLock { $0 }, 3)
        XCTAssertEqual(generated.generatedThumbnailFilenames?.count, 3)

        // Click variation #2 with blank title -> saves Studio_Session_09_thumb.jpg into recordingsDir at 1280x720
        let var2 = try XCTUnwrap(generated.generatedThumbnailFilenames?[1])
        let downloadBlank = try await state.uploadQueueManager.selectAndDownloadGeneratedThumbnail(
            variationFilename: var2,
            forItemID: item.id,
            userTitleOverride: ""
        )
        XCTAssertEqual(downloadBlank.savedURL.deletingLastPathComponent().path, recordingsDir.path)
        XCTAssertEqual(downloadBlank.savedURL.lastPathComponent, "Studio_Session_09_thumb.jpg")
        XCTAssertEqual(downloadBlank.item.localThumbnailFilePath, downloadBlank.savedURL.path)
        let savedBytes = try Data(contentsOf: downloadBlank.savedURL)
        let dims = Self.imageDimensions(of: savedBytes)
        XCTAssertEqual(dims?.width, 1280)
        XCTAssertEqual(dims?.height, 720)

        // Click variation #3 with custom title -> saves Custom Title_thumb.jpg into recordingsDir
        let var3 = try XCTUnwrap(generated.generatedThumbnailFilenames?[2])
        let downloadTitled = try await state.uploadQueueManager.selectAndDownloadGeneratedThumbnail(
            variationFilename: var3,
            forItemID: item.id,
            userTitleOverride: "Custom Title"
        )
        XCTAssertEqual(downloadTitled.savedURL.lastPathComponent, "Custom Title_thumb.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadTitled.savedURL.path))

        // 5. Cancel upload resets .uploading status back to .draft and clears progress
        var uploadingCopy = downloadTitled.item
        uploadingCopy.status = .uploading
        try await state.uploadQueueManager.updateItem(uploadingCopy)
        state.uploadQueueManager.cancelUpload(id: item.id)
        let afterCancel = try XCTUnwrap(state.uploadQueueManager.items.first(where: { $0.id == item.id }))
        XCTAssertEqual(afterCancel.status, .draft)
        XCTAssertEqual(state.uploadQueueManager.progressByItemID[item.id], 0)
    }

    // MARK: - Build 24: YouTube Illegal Description Validator & Per-Profile Video Content Description Presets

    @MainActor
    func testYouTubeDescriptionValidatorAndPerProfileDescriptionPresets() throws {
        // 1. Clean description passes
        let clean = YouTubeDescriptionValidator.validate("00:00 Intro - Welcome to CamSlamm!\nCheck out https://example.com")
        XCTAssertFalse(clean.hasIllegalText)
        XCTAssertTrue(clean.illegalRanges.isEmpty)

        // 2. HTML tags (<...>) detected and ranged accurately
        let htmlText = "Watch <b>now</b>!"
        let htmlResult = YouTubeDescriptionValidator.validate(htmlText)
        XCTAssertTrue(htmlResult.hasIllegalText)
        let htmlSlices = htmlResult.illegalRanges.map { (htmlText as NSString).substring(with: $0) }
        XCTAssertEqual(htmlSlices, ["<b>", "</b>"])

        // 3. Standalone angle brackets (< and >) detected
        let bracketText = "I <3 Swift and 5 > 3"
        let bracketResult = YouTubeDescriptionValidator.validate(bracketText)
        XCTAssertTrue(bracketResult.hasIllegalText)
        let bracketSlices = bracketResult.illegalRanges.map { (bracketText as NSString).substring(with: $0) }
        XCTAssertEqual(bracketSlices, ["<", ">"])

        // 4. Control character detected (while \n and \t remain valid)
        let controlResult = YouTubeDescriptionValidator.validate("Line 1\n\tBad\u{0007}Bell")
        XCTAssertTrue(controlResult.hasIllegalText)
        XCTAssertEqual(controlResult.illegalRanges.count, 1)

        // 5. > 5,000 UTF-8 bytes overflow range detected
        let longText = String(repeating: "a", count: 5_005)
        let overflowResult = YouTubeDescriptionValidator.validate(longText)
        XCTAssertTrue(overflowResult.hasIllegalText)
        XCTAssertEqual(overflowResult.utf8ByteCount, 5_005)
        XCTAssertEqual(overflowResult.illegalRanges, [NSRange(location: 5_000, length: 5)])

        // 6. Per-Profile Video Content Description Presets: unique name, profile isolation, Default & delete
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild24Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        let profile1ID = state.activeProfileID
        let profile2 = state.createProfile(name: "Second Channel")
        let profile2ID = profile2.id

        // Empty name throws
        XCTAssertThrowsError(
            try state.saveVideoDescriptionPreset(name: "  ", descriptionText: "Hello", forProfileID: profile1ID)
        ) { error in
            XCTAssertEqual(error as? VideoDescriptionPresetError, .emptyName)
        }

        let p1Preset = try state.saveVideoDescriptionPreset(
            name: "Channel Default Description",
            descriptionText: "Subscribe to Channel 1!",
            forProfileID: profile1ID
        )

        // Case-insensitive duplicate in same profile throws
        XCTAssertThrowsError(
            try state.saveVideoDescriptionPreset(
                name: "channel default description",
                descriptionText: "Other",
                forProfileID: profile1ID
            )
        ) { error in
            XCTAssertEqual(error as? VideoDescriptionPresetError, .duplicateName("channel default description"))
        }

        // Same preset name IS allowed in Profile 2 (presets are strictly per-Profile)
        let p2Preset = try state.saveVideoDescriptionPreset(
            name: "Channel Default Description",
            descriptionText: "Subscribe to Channel 2!",
            forProfileID: profile2ID
        )
        XCTAssertNotEqual(p1Preset.id, p2Preset.id)

        // Set Default description preset for Profile 1 -> effectiveDefaultVideoDescription returns it
        state.setDefaultVideoDescriptionPresetID(p1Preset.id, forProfileID: profile1ID)
        let updatedP1 = try XCTUnwrap(state.profiles.first(where: { $0.id == profile1ID }))
        XCTAssertEqual(updatedP1.effectiveDefaultVideoDescription, "Subscribe to Channel 1!")

        // Deleting default preset clears defaultVideoDescriptionPresetID
        state.deleteVideoDescriptionPreset(id: p1Preset.id, forProfileID: profile1ID)
        let afterDeleteP1 = try XCTUnwrap(state.profiles.first(where: { $0.id == profile1ID }))
        XCTAssertTrue(afterDeleteP1.videoDescriptionPresets.isEmpty)
        XCTAssertNil(afterDeleteP1.defaultVideoDescriptionPresetID)
        XCTAssertEqual(afterDeleteP1.effectiveDefaultVideoDescription, "")

        // Profile 2's preset remains intact
        let intactP2 = try XCTUnwrap(state.profiles.first(where: { $0.id == profile2ID }))
        XCTAssertEqual(intactP2.videoDescriptionPresets.count, 1)
    }

    // MARK: - Build 25: 1280x1280 Max Size, Proportional _reduced Save, Queue Import/Delete, Filename Fallback & Get Key URLs

    @MainActor
    func testBuild25Max1280x1280ReduceImageQueueImportDeleteFilenameFallbackAndGetKeyURLs() async throws {
        // 1. Get Key URLs for Gemini and OpenAI
        XCTAssertEqual(AIImageProvider.gemini.getAPIKeyURL.absoluteString, "https://aistudio.google.com/api-keys")
        XCTAssertEqual(AIImageProvider.openAI.getAPIKeyURL.absoluteString, "https://platform.openai.com/home")

        // 2. Max prompt image dimensions are 1280x1280
        XCTAssertEqual(ThumbnailPromptImageRef.maxPixelWidth, 1280)
        XCTAssertEqual(ThumbnailPromptImageRef.maxPixelHeight, 1280)

        // 3. Proportional downscaling inside 1280x1280 (landscape 3840x2160 -> 1280x720, portrait 1600x2000 -> 1024x1280)
        let wide4K = try Self.makeSyntheticPNG(width: 3840, height: 2160)
        let reducedLandscape = try ThumbnailImageProcessor.reduceImageToMaxDimensions(rawData: wide4K, preferredExtension: "png")
        XCTAssertEqual(reducedLandscape.width, 1280)
        XCTAssertEqual(reducedLandscape.height, 720)
        XCTAssertEqual(reducedLandscape.fileExtension, "png")
        let landscapeDims = Self.imageDimensions(of: reducedLandscape.data)
        XCTAssertEqual(landscapeDims?.width, 1280)
        XCTAssertEqual(landscapeDims?.height, 720)

        let tallPortrait = try Self.makeSyntheticPNG(width: 1600, height: 2000)
        let reducedPortrait = try ThumbnailImageProcessor.reduceImageToMaxDimensions(rawData: tallPortrait, preferredExtension: "jpg")
        XCTAssertEqual(reducedPortrait.width, 1024)
        XCTAssertEqual(reducedPortrait.height, 1280)
        XCTAssertEqual(reducedPortrait.fileExtension, "jpg")

        XCTAssertEqual(
            ThumbnailImageProcessor.reducedOutputFilename(originalURL: URL(fileURLWithPath: "/tmp/Banner_Hero.png"), outputExtension: "png"),
            "Banner_Hero_reduced.png"
        )

        // 4. Queue "+" importVideoFile, filename fallback (never "Untitled Recording"), _reduced save beside video, and remove vs delete file
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild25Test-\(UUID().uuidString)", isDirectory: true)
        let videoFolder = tempDir.appendingPathComponent("Videos", isDirectory: true)
        let assetsFolder = tempDir.appendingPathComponent("Assets", isDirectory: true)
        try FileManager.default.createDirectory(at: videoFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assetsFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let state = AppState(store: store, startHardware: false)

        let importedVideoURL = videoFolder.appendingPathComponent("Imported_Demo_01.mov")
        try Data([0x00, 0x01, 0x02, 0x03, 0x04]).write(to: importedVideoURL)

        let importedItem = try await state.uploadQueueManager.importVideoFile(
            url: importedVideoURL,
            profile: state.activeProfile
        )
        XCTAssertEqual(importedItem.title, "")
        XCTAssertEqual(importedItem.sidebarDisplayTitle, "Imported_Demo_01.mov")
        XCTAssertNotEqual(importedItem.sidebarDisplayTitle, "Untitled Recording")
        XCTAssertEqual(
            UploadQueueManager.effectiveUploadTitle(userTitle: "", videoURL: nil, fallbackSlug: importedItem.sourceFilename),
            "Imported_Demo_01"
        )

        // Legacy item without sourceFilename still resolves actual filename from bookmark (never "Untitled Recording")
        let legacyURL = videoFolder.appendingPathComponent("Legacy_Clip_2026.mov")
        try Data([0xAA, 0xBB]).write(to: legacyURL)
        let legacyItem = UploadQueueItem(
            profileID: state.activeProfile.id,
            videoFileBookmark: Data(legacyURL.absoluteString.utf8),
            sourceFilename: nil,
            durationSeconds: 10,
            fileSizeBytes: 2,
            title: ""
        )
        XCTAssertEqual(legacyItem.sidebarDisplayTitle, "Legacy_Clip_2026.mov")
        XCTAssertNotEqual(legacyItem.sidebarDisplayTitle, "Untitled Recording")

        // Saving reduced prompt image writes <filename>_reduced.png in the same folder as the video file
        let oversizedSourceURL = assetsFolder.appendingPathComponent("BigGraphic.png")
        try wide4K.write(to: oversizedSourceURL)
        let reducedResult = try await state.uploadQueueManager.saveReducedPromptImage(
            sourceURL: oversizedSourceURL,
            forItem: importedItem
        )
        XCTAssertEqual(
            reducedResult.savedURL.deletingLastPathComponent().resolvingSymlinksInPath().path,
            videoFolder.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(reducedResult.savedURL.lastPathComponent, "BigGraphic_reduced.png")
        XCTAssertTrue(reducedResult.ref.existsOnDisk)
        let savedReducedDims = Self.imageDimensions(of: try Data(contentsOf: reducedResult.savedURL))
        XCTAssertEqual(savedReducedDims?.width, 1280)
        XCTAssertEqual(savedReducedDims?.height, 720)

        // Remove from Queue keeps video file on disk; Remove from Queue and Delete Video File deletes it
        let secondVideoURL = videoFolder.appendingPathComponent("ToDelete_02.mov")
        try Data([0x10, 0x20, 0x30]).write(to: secondVideoURL)
        let secondItem = try await state.uploadQueueManager.importVideoFile(
            url: secondVideoURL,
            profile: state.activeProfile
        )

        try await state.uploadQueueManager.removeItem(id: importedItem.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: importedVideoURL.path))

        try await state.uploadQueueManager.removeItemAndDeleteVideoFile(id: secondItem.id, useTrash: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondVideoURL.path))
        XCTAssertTrue(state.uploadQueueManager.items.isEmpty)
    }

    // MARK: - Build 26: Rec Time Format, 100-Char Title Limit & Draft Snapshot Retention

    @MainActor
    func testBuild26RecordedAgoTitleLimitAndDraftSnapshotRetention() {
        let now = Date(timeIntervalSince1970: 1_700_200_000)

        // < 1 hour: Rec M min(s) S sec(s) ago (0 & >1 use 's', 1 is singular)
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 1_000_000, createdAt: now, now: now),
            "1.0 MB • Rec 0 mins 0 secs ago"
        )
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 1_000_000, createdAt: now.addingTimeInterval(-61), now: now),
            "1.0 MB • Rec 1 min 1 sec ago"
        )
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 1_000_000, createdAt: now.addingTimeInterval(-125), now: now),
            "1.0 MB • Rec 2 mins 5 secs ago"
        )

        // 1 hour ..< 1 day: Rec H hr(s) M min(s) ago
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 2_000_000, createdAt: now.addingTimeInterval(-3_600), now: now),
            "2.0 MB • Rec 1 hr 0 mins ago"
        )
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 2_000_000, createdAt: now.addingTimeInterval(-(2 * 3_600 + 3 * 60)), now: now),
            "2.0 MB • Rec 2 hrs 3 mins ago"
        )

        // >= 1 day: Rec D day(s) H hr(s) ago
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 3_000_000, createdAt: now.addingTimeInterval(-86_400), now: now),
            "3.0 MB • Rec 1 day 0 hrs ago"
        )
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 3_000_000, createdAt: now.addingTimeInterval(-(86_400 + 3_600)), now: now),
            "3.0 MB • Rec 1 day 1 hr ago"
        )
        XCTAssertEqual(
            UploadQueueManager.recordedAgoDescription(fileSizeBytes: 3_000_000, createdAt: now.addingTimeInterval(-(3 * 86_400 + 5 * 3_600)), now: now),
            "3.0 MB • Rec 3 days 5 hrs ago"
        )

        // YouTube 100-character Video Title limit
        let exact100 = String(repeating: "a", count: 100)
        XCTAssertEqual(YouTubeTitleValidator.clamp(exact100), exact100)
        let over100 = exact100 + "EXTRA"
        XCTAssertEqual(YouTubeTitleValidator.clamp(over100).count, 100)
        XCTAssertEqual(YouTubeTitleValidator.clamp(over100), exact100)

        // Draft snapshot tracks editable fields while excluding transcript & generated thumbnails
        var item = UploadQueueItem(
            profileID: UUID(),
            videoFileBookmark: Data("/tmp/demo.mov".utf8),
            sourceFilename: "demo.mov",
            durationSeconds: 15,
            fileSizeBytes: 5_000_000,
            title: "Original Title",
            description: "Desc",
            tags: ["swift", "macos"],
            privacyStatus: .private,
            categoryID: "22"
        )
        let baseline = item.draftSnapshot
        item.transcript = "Generated transcript text"
        item.localThumbnailFilename = "thumb_1.jpg"
        item.generatedThumbnailFilenames = ["thumb_1.jpg", "thumb_2.jpg"]
        XCTAssertEqual(item.draftSnapshot, baseline, "Transcripts and generated thumbnails must not dirty or be reverted by draft snapshots")

        var edited = baseline
        edited.title = "Unsaved Title"
        XCTAssertNotEqual(edited, item.draftSnapshot)
        XCTAssertEqual(item.sidebarDisplayTitle, "Original Title")
    }

    // MARK: - Build 27: 16:9 Aspect Ratio, Remove Thumbnail, AI Prompt Default & Tags Presets

    @MainActor
    func testBuild27AspectRatioRemoveThumbnailDefaultPromptPresetAndTagsPresets() async throws {
        // 1. 16:9 aspect ratio validation
        XCTAssertTrue(ThumbnailImageProcessor.isSixteenByNine(width: 1280, height: 720))
        XCTAssertTrue(ThumbnailImageProcessor.isSixteenByNine(width: 1920, height: 1080))
        XCTAssertTrue(ThumbnailImageProcessor.isSixteenByNine(width: 3840, height: 2160))
        XCTAssertFalse(ThumbnailImageProcessor.isSixteenByNine(width: 1024, height: 1024))
        XCTAssertFalse(ThumbnailImageProcessor.isSixteenByNine(width: 1600, height: 1200))
        XCTAssertFalse(ThumbnailImageProcessor.isSixteenByNine(width: 0, height: 720))

        // 2. Setup isolated temp store & AppState
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild27Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = JSONStore(baseDirectory: tempDir)
        let state = AppState(store: store, apiKeyStorage: InMemoryAPIKeyStorage())
        let profileID = state.activeProfile.id

        // 3. Per-Profile Tags Presets: save, duplicate rejection, default, auto-populate on import, delete
        let tagsPreset = try state.saveVideoTagsPreset(
            name: "Dev Vlog Tags",
            tags: ["swift", "macos", "camslamm"],
            forProfileID: profileID
        )
        XCTAssertThrowsError(
            try state.saveVideoTagsPreset(name: "dev vlog tags", tags: ["dup"], forProfileID: profileID)
        ) { error in
            XCTAssertEqual(error as? VideoTagsPresetError, .duplicateName("dev vlog tags"))
        }
        state.setDefaultVideoTagsPresetID(tagsPreset.id, forProfileID: profileID)
        XCTAssertEqual(state.activeProfile.effectiveDefaultVideoTags, ["swift", "macos", "camslamm"])

        // 4. AI Thumbnail Prompt Default Preset: save, persist, set default, auto-populate on import
        let thumbPreset = try state.saveThumbnailPreset(
            name: "Bold Tech Style",
            promptDescription: "High contrast cyan & yellow split layout",
            images: []
        )
        try await store.saveThumbnailPresets(state.thumbnailPromptPresets)
        state.setDefaultThumbnailPresetID(thumbPreset.id, forProfileID: profileID)
        XCTAssertEqual(state.activeProfile.defaultThumbnailPresetID, thumbPreset.id)

        // 5. Importing a video auto-applies default Tags Preset and default AI Thumbnail Preset
        let videoURL = tempDir.appendingPathComponent("Demo_27.mov")
        try Data([0x00, 0x01, 0x02]).write(to: videoURL)
        let imported = try await state.uploadQueueManager.importVideoFile(
            url: videoURL,
            profile: state.activeProfile
        )
        XCTAssertEqual(imported.tags, ["swift", "macos", "camslamm"])
        XCTAssertEqual(imported.selectedVideoTagsPresetID, tagsPreset.id)
        XCTAssertEqual(imported.thumbnailPromptDescription, "High contrast cyan & yellow split layout")
        XCTAssertEqual(imported.selectedThumbnailPresetID, thumbPreset.id)

        // 6. Set thumbnail then Remove Image clears thumbnail fields without deleting original image file
        let sampleImageURL = tempDir.appendingPathComponent("thumb_source.png")
        try Self.makeSyntheticPNG(width: 1280, height: 720).write(to: sampleImageURL)
        let withThumb = try await state.uploadQueueManager.setThumbnailImageData(
            try Data(contentsOf: sampleImageURL),
            sourceFilePath: sampleImageURL.path,
            forItemID: imported.id
        )
        XCTAssertNotNil(withThumb.localThumbnailFilename)
        XCTAssertEqual(withThumb.localThumbnailFilePath, sampleImageURL.path)

        let cleared = try await state.uploadQueueManager.removeThumbnail(forItemID: imported.id)
        XCTAssertNil(cleared.localThumbnailFilename)
        XCTAssertNil(cleared.localThumbnailFilePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sampleImageURL.path))

        // 7. Deleting presets clears their Default references on Profile
        state.deleteVideoTagsPreset(id: tagsPreset.id, forProfileID: profileID)
        XCTAssertNil(state.activeProfile.defaultVideoTagsPresetID)
        state.deleteThumbnailPreset(id: thumbPreset.id)
        XCTAssertNil(state.activeProfile.defaultThumbnailPresetID)
    }

    // MARK: - Build 28: Auto-Generate Transcript File Input, Improved Prompt & Delete Generated Variation

    @MainActor
    func testBuild28AutoGenerateTranscriptFilePromptAndDeleteGeneratedVariation() async throws {
        defer { Module4MockURLProtocol.setHandler(nil) }

        let syntheticPNG = try Self.makeSyntheticPNG(width: 640, height: 360)
        let syntheticB64 = syntheticPNG.base64EncodedString()
        let sampleTranscript = "Welcome to CamSlamm! Today we cut our editing time in half with live scene overlays."

        // 1. Verify improved auto-generate prompt contents
        let builtPrompt = AIThumbnailGenerator.buildAutoGenerateThumbnailPrompt(
            topic: "Live Overlays Demo",
            transcriptSummary: nil,
            hasAttachedTranscriptFile: true,
            template: ThumbnailTemplate(),
            hasReferenceImage: false,
            hasCameraFrame: false
        )
        XCTAssertTrue(builtPrompt.contains("1280×720"))
        XCTAssertTrue(builtPrompt.contains("bottom-right corner"))
        XCTAssertTrue(builtPrompt.contains("attached video transcript file"))

        final class LockedCapture<Value>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: Value
            init(_ initial: Value) { self.storage = initial }
            func get() -> Value { lock.withLock { storage } }
            func set(_ newValue: Value) { lock.withLock { storage = newValue } }
        }

        // 2. Gemini auto-generate attaches the transcript as text/plain inline_data
        let geminiStorage = InMemoryAPIKeyStorage()
        try geminiStorage.saveAPIKey("test-gemini-key", for: .gemini)
        let geminiGenerator = AIThumbnailGenerator(apiKeyStorage: geminiStorage, urlSession: makeMockSession())

        let capturedGeminiTranscript = LockedCapture<String?>(nil)

        Module4MockURLProtocol.setHandler { request in
            let body = Self.drainRequestBody(request)
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let contents = json["contents"] as? [[String: Any]],
               let parts = contents.first?["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = part["inline_data"] as? [String: Any],
                       inline["mime_type"] as? String == "text/plain",
                       let b64 = inline["data"] as? String,
                       let decodedData = Data(base64Encoded: b64),
                       let text = String(data: decodedData, encoding: .utf8) {
                        capturedGeminiTranscript.set(text)
                    }
                }
            }
            let responseJSON: [String: Any] = [
                "candidates": [
                    [
                        "content": [
                            "parts": [
                                ["inlineData": ["mimeType": "image/png", "data": syntheticB64]]
                            ]
                        ]
                    ]
                ]
            ]
            let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
            let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (http, responseData)
        }

        let geminiJPEG = try await geminiGenerator.generateThumbnailJPEG(
            topic: "Live Overlays",
            template: ThumbnailTemplate(provider: .gemini),
            transcriptText: sampleTranscript,
            useAutoTranscriptPrompt: true
        )
        XCTAssertFalse(geminiJPEG.isEmpty)
        XCTAssertEqual(capturedGeminiTranscript.get(), sampleTranscript)

        // 3. OpenAI auto-generate summarizes transcript via chat/completions, then calls images/generations
        let openAIStorage = InMemoryAPIKeyStorage()
        try openAIStorage.saveAPIKey("test-openai-key", for: .openAI)
        let openAIGenerator = AIThumbnailGenerator(apiKeyStorage: openAIStorage, urlSession: makeMockSession())

        let sawOpenAISummaryCall = LockedCapture<Bool>(false)
        let capturedOpenAIImagePrompt = LockedCapture<String?>(nil)

        Module4MockURLProtocol.setHandler { request in
            let urlStr = request.url?.absoluteString ?? ""
            let body = Self.drainRequestBody(request)
            if urlStr.contains("/v1/chat/completions") {
                sawOpenAISummaryCall.set(true)
                let summaryResp: [String: Any] = [
                    "choices": [
                        ["message": ["content": "Cut video editing time in half with real-time overlays."]]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: summaryResp)
                let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (http, data)
            } else {
                if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let prompt = json["prompt"] as? String {
                    capturedOpenAIImagePrompt.set(prompt)
                }
                let imgResp: [String: Any] = ["data": [["b64_json": syntheticB64]]]
                let data = try JSONSerialization.data(withJSONObject: imgResp)
                let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (http, data)
            }
        }

        let openAIJPEG = try await openAIGenerator.generateThumbnailJPEG(
            topic: "Live Overlays",
            template: ThumbnailTemplate(provider: .openAI),
            transcriptText: sampleTranscript,
            useAutoTranscriptPrompt: true
        )
        XCTAssertFalse(openAIJPEG.isEmpty)
        XCTAssertTrue(sawOpenAISummaryCall.get())
        let promptUsed = capturedOpenAIImagePrompt.get() ?? ""
        XCTAssertTrue(promptUsed.contains("Cut video editing time in half with real-time overlays."))

        // 4. Delete generated variation deletes file from disk and clears active thumbnail if selected
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild28Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = JSONStore(baseDirectory: tempDir)
        let state = AppState(store: store, apiKeyStorage: InMemoryAPIKeyStorage())
        let thumbDir = try await store.thumbnailsDirectory()

        let var1 = "thumb_var1.jpg"
        let var2 = "thumb_var2.jpg"
        let var1URL = thumbDir.appendingPathComponent(var1)
        let var2URL = thumbDir.appendingPathComponent(var2)
        try syntheticPNG.write(to: var1URL)
        try syntheticPNG.write(to: var2URL)

        let item = UploadQueueItem(
            profileID: state.activeProfile.id,
            videoFileBookmark: Data("/tmp/demo28.mov".utf8),
            sourceFilename: "demo28.mov",
            durationSeconds: 30,
            fileSizeBytes: 1_000_000,
            localThumbnailFilename: var1,
            localThumbnailFilePath: var1URL.path,
            generatedThumbnailFilenames: [var1, var2]
        )
        try await state.uploadQueueManager.enqueue(item)

        // Deleting non-active var2 keeps var1 active
        let afterDeleteVar2 = try await state.uploadQueueManager.deleteGeneratedThumbnailVariation(
            filename: var2,
            forItemID: item.id
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: var2URL.path))
        XCTAssertEqual(afterDeleteVar2.generatedThumbnailFilenames, [var1])
        XCTAssertEqual(afterDeleteVar2.localThumbnailFilename, var1)

        // Deleting active var1 removes file and clears localThumbnailFilename
        let afterDeleteVar1 = try await state.uploadQueueManager.deleteGeneratedThumbnailVariation(
            filename: var1,
            forItemID: item.id
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: var1URL.path))
        XCTAssertNil(afterDeleteVar1.generatedThumbnailFilenames)
        XCTAssertNil(afterDeleteVar1.localThumbnailFilename)
        XCTAssertNil(afterDeleteVar1.localThumbnailFilePath)
    }
}




