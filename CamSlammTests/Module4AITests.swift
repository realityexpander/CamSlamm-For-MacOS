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
}
