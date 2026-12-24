import XCTest
@testable import CamSlamm

final class CamSlammModelsTests: XCTestCase {
    func testProfileAndUploadQueueRoundTripPersistence() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = JSONStore(baseDirectory: tempDir)

        let layer = VideoLayer(
            name: "Lower Third",
            sourceType: .text(content: "Hello CamSlamm", style: TextOverlayStyle()),
            frame: CGRect(x: 0.05, y: 0.8, width: 0.5, height: 0.12),
            zIndex: 1
        )
        let scene = Scene(
            name: "Main Camera",
            sourceMode: .camera,
            primaryCameraDeviceIDs: ["camera-1"],
            layers: [layer],
            audioMix: [AudioSourceMixConfig(id: "mic-1", gain: 1.0, isMuted: false)]
        )
        let globalWatermark = VideoLayer(
            name: "Channel Logo",
            sourceType: .image(bookmark: Data([0xAA, 0xBB])),
            frame: CGRect(x: 0.85, y: 0.05, width: 0.1, height: 0.1),
            zIndex: 99
        )
        let profile = Profile(
            name: "Primary Channel",
            resolution: .fhd1080p60,
            codec: .h264,
            container: .movFragmented,
            scenes: [scene],
            globalLayers: [globalWatermark],
            youtubeChannel: YouTubeChannelConfig(
                channelID: "UC123456",
                channelTitle: "Test Channel",
                defaultPrivacyStatus: .private
            )
        )

        try await store.saveProfiles([profile])
        let loadedProfiles = try await store.loadProfiles()
        XCTAssertEqual(loadedProfiles.count, 1)
        XCTAssertEqual(loadedProfiles.first?.name, "Primary Channel")
        XCTAssertEqual(loadedProfiles.first?.container, .movFragmented)
        XCTAssertEqual(loadedProfiles.first?.scenes.first?.layers.count, 1)
        XCTAssertEqual(loadedProfiles.first?.globalLayers.count, 1)

        let queueItem = UploadQueueItem(
            profileID: profile.id,
            videoFileBookmark: Data([0x01, 0x02, 0x03]),
            durationSeconds: 125.0,
            fileSizeBytes: 50_000_000,
            title: "Test Recording",
            privacyStatus: .private
        )
        try await store.saveUploadQueue([queueItem])
        let loadedQueue = try await store.loadUploadQueue()
        XCTAssertEqual(loadedQueue.count, 1)
        XCTAssertEqual(loadedQueue.first?.status, .draft)
        XCTAssertEqual(loadedQueue.first?.privacyStatus, .private)
    }
}
