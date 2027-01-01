import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import XCTest
@testable import CamSlamm

final class Module2CompositorAndRecorderTests: XCTestCase {

    // MARK: - LayerAnimationState & Easing

    func testEasingCurvesBoundaryAndMonotonicity() {
        for easing in TransitionEasing.allCases {
            XCTAssertEqual(easing.evaluate(0.0), 0.0, accuracy: 1e-6)
            XCTAssertEqual(easing.evaluate(1.0), 1.0, accuracy: 1e-6)
            let mid = easing.evaluate(0.5)
            XCTAssertGreaterThan(mid, 0.0)
            if easing == .overshoot {
                XCTAssertGreaterThan(mid, 1.0)
            } else {
                XCTAssertLessThan(mid, 1.0)
            }
        }
        XCTAssertLessThan(TransitionEasing.easeIn.evaluate(0.5), 0.5)
        XCTAssertGreaterThan(TransitionEasing.easeOut.evaluate(0.5), 0.5)
        XCTAssertEqual(TransitionEasing.easeInOut.evaluate(0.5), 0.5, accuracy: 1e-6)
    }

    func testLayerAnimationEnterSlideAndFadeAndExitHide() {
        var state = LayerAnimationState(initiallyVisible: false)
        XCTAssertEqual(state.evaluate(at: 0.0), .hidden)

        let enter = LayerTransition.slideAndFade(edge: .left, duration: 0.4, easing: .linear)
        let exit = LayerTransition.fade(duration: 0.2, easing: .linear)

        // Trigger enter at t = 1.0
        state.setVisible(true, at: 1.0, enterTransition: enter, exitTransition: exit)
        let midEnter = state.evaluate(at: 1.2) // 50%
        XCTAssertTrue(midEnter.shouldRender)
        XCTAssertEqual(midEnter.alphaMultiplier, 0.5, accuracy: 0.01)
        XCTAssertEqual(midEnter.normalizedTranslation.dx, -0.5, accuracy: 0.01)
        XCTAssertEqual(midEnter.normalizedTranslation.dy, 0.0, accuracy: 0.01)

        // Completed enter at t = 1.5
        let full = state.evaluate(at: 1.5)
        XCTAssertEqual(full, .fullyVisible)

        // Trigger exit at t = 2.0
        state.setVisible(false, at: 2.0, enterTransition: enter, exitTransition: exit)
        let midExit = state.evaluate(at: 2.1) // 50%
        XCTAssertTrue(midExit.shouldRender)
        XCTAssertEqual(midExit.alphaMultiplier, 0.5, accuracy: 0.01)

        // Completed exit at t = 2.25
        let doneExit = state.evaluate(at: 2.25)
        XCTAssertEqual(doneExit, .hidden)
    }

    // MARK: - SceneCompositor (Multi-Camera Split-Screen, Overlays, Global Layers, Cross-Dissolve)

    func testSceneCompositorRendersMultiLayerSceneAndGlobalOverlays() throws {
        let compositor = SceneCompositor()

        let camA = try makeSolidPixelBuffer(width: 640, height: 360, r: 220, g: 40, b: 40)
        let camB = try makeSolidPixelBuffer(width: 640, height: 360, r: 40, g: 80, b: 220)

        let textLayer = VideoLayer(
            name: "Lower Third",
            sourceType: .text(
                content: "CamSlamm Live Studio",
                style: TextOverlayStyle(
                    fontSize: 48,
                    textColorHex: "#FFFFFF",
                    backgroundColorHex: "#000000CC",
                    isLowerThird: true
                )
            ),
            frame: CGRect(x: 0.05, y: 0.78, width: 0.45, height: 0.14),
            zIndex: 1,
            cornerRadius: 10,
            borderWidth: 2,
            borderColorHex: "#FFCC00"
        )

        let globalWatermark = VideoLayer(
            name: "Global Badge",
            sourceType: .text(
                content: "ALL SCENES",
                style: TextOverlayStyle(fontSize: 28, textColorHex: "#FFFFFF", backgroundColorHex: "#FF0000FF")
            ),
            frame: CGRect(x: 0.80, y: 0.04, width: 0.16, height: 0.08),
            zIndex: 100,
            rotationDegrees: -5
        )

        let sceneA = Scene(
            name: "Split Cam",
            sourceMode: .camera,
            primaryCameraDeviceIDs: ["camA", "camB"],
            layers: [textLayer]
        )
        let sceneB = Scene(
            name: "Blank Outgoing",
            sourceMode: .blank,
            layers: []
        )

        let input = CompositorFrameInput(
            cameraFrames: ["camA": camA, "camB": camB],
            cameraEffects: [
                "camA": CameraEffectConfig(zoom: 1.5, panX: 0.2, isMirrored: true),
                "camB": CameraEffectConfig(cropLeft: 0.1, cropRight: 0.1)
            ],
            elapsedTime: 0.25
        )

        let dissolve = SceneCrossDissolveState(outgoingScene: sceneB, startTime: 0.0, duration: 0.5)
        let output = try compositor.renderFrame(
            scene: sceneA,
            globalLayers: [globalWatermark],
            resolution: .fhd1080p60,
            input: input,
            crossDissolve: dissolve
        )

        XCTAssertEqual(output.width, 1920)
        XCTAssertEqual(output.height, 1080)

        // Verify output pixel buffer has non-black composited content.
        let nonZeroPixelCount = countBrightPixels(in: output.pixelBuffer)
        XCTAssertGreaterThan(nonZeroPixelCount, 100)

        // Verify CGImage conversion for preview / still export works.
        let cgImage = compositor.makeCGImage(from: output)
        XCTAssertNotNil(cgImage)
        XCTAssertEqual(cgImage?.width, 1920)
        XCTAssertEqual(cgImage?.height, 1080)
    }

    // MARK: - ScenePresentationController (Preview Mode / Publish)

    @MainActor
    func testPreviewModeIsolatesStagedEditsUntilPublish() {
        let initial = Scene(name: "Main Cam", sourceMode: .camera, primaryCameraDeviceIDs: ["cam1"])
        let other = Scene(name: "Screen Share", sourceMode: .screenShare)
        let controller = ScenePresentationController(initialScene: initial)
        controller.defaultSwitchTransition = .crossDissolve(duration: 0.3)

        controller.enterPreviewMode()
        XCTAssertTrue(controller.isPreviewMode)

        // Stage a switch to Screen Share while live remains Main Cam.
        controller.selectScene(other, at: 10.0)
        XCTAssertEqual(controller.liveScene.id, initial.id)
        XCTAssertEqual(controller.stagedScene?.id, other.id)
        XCTAssertEqual(controller.editableScene.id, other.id)

        // Leaving Preview Mode discards staged edits.
        controller.leavePreviewMode()
        XCTAssertFalse(controller.isPreviewMode)
        XCTAssertEqual(controller.liveScene.id, initial.id)

        // Re-enter, stage Screen Share, then Publish.
        controller.enterPreviewMode()
        controller.selectScene(other, at: 11.0)
        let published = controller.publishPreview(at: 12.0)

        XCTAssertFalse(controller.isPreviewMode)
        XCTAssertEqual(published.id, other.id)
        XCTAssertEqual(controller.liveScene.id, other.id)
        XCTAssertEqual(controller.lastUsedSceneID, initial.id)
        XCTAssertNotNil(controller.activeCrossDissolve)
    }

    // MARK: - RecordingEngine (Crash-Safe Fragmented .mov + Pause/Resume + Draft UploadQueueItem)

    func testRecordingEngineWritesFragmentedMovWithPauseResumeAndCreatesDraftQueueItem() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammRecTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = JSONStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let recorder = RecordingEngine(store: store)
        let compositor = SceneCompositor()

        let profile = Profile(
            name: "Tech Channel",
            resolution: .fhd1080p60,
            codec: .h264,
            container: .movFragmented,
            scenes: [Scene(name: "Blank", sourceMode: .blank)],
            youtubeChannel: YouTubeChannelConfig(
                channelID: "UC_TEST_01",
                channelTitle: "Tech Channel",
                defaultPrivacyStatus: .unlisted,
                defaultCategoryID: "28",
                defaultDescriptionFooter: "Recorded with CamSlamm",
                defaultTags: ["macos", "camslamm"]
            )
        )

        let recordingsDir = tempDir.appendingPathComponent("Recordings", isDirectory: true)
        let expectedURL = try recorder.startRecording(profile: profile, explicitOutputDirectory: recordingsDir)
        XCTAssertEqual(expectedURL.pathExtension, "mov")

        let camFrame = try makeSolidPixelBuffer(width: 640, height: 360, r: 60, g: 180, b: 90)
        let scene = Scene(name: "Cam", sourceMode: .camera, primaryCameraDeviceIDs: ["cam1"])
        let input = CompositorFrameInput(cameraFrames: ["cam1": camFrame], elapsedTime: 0)

        // Feed 15 frames (0.0s ... 0.25s at 60fps) + audio blocks.
        let baseSeconds = 100.0
        for i in 0..<15 {
            let pts = CMTime(seconds: baseSeconds + Double(i) / 60.0, preferredTimescale: 600)
            let frame = try compositor.renderFrame(
                scene: scene,
                globalLayers: [],
                resolution: .fhd1080p60,
                input: input,
                hostTime: pts
            )
            recorder.appendVideoFrame(frame)

            let audioSamples = [Float](repeating: 0.15, count: 480 * 2)
            let audioBlock = MixedAudioBlock(
                interleavedSamples: audioSamples,
                frameCount: 480,
                hostTime: pts,
                masterLevel: .fromLinear(rms: 0.15, peak: 0.15),
                sourceLevels: [:],
                feedbackStatus: .clear
            )
            recorder.appendAudioBlock(audioBlock)
            try await Task.sleep(for: .milliseconds(20))
        }

        // Pause for 5.0 seconds and feed a frame that must be ignored while paused.
        let pauseTime = CMTime(seconds: baseSeconds + 0.30, preferredTimescale: 600)
        recorder.pauseRecording(at: pauseTime)
        let droppedFrame = try compositor.renderFrame(
            scene: scene,
            globalLayers: [],
            resolution: .fhd1080p60,
            input: input,
            hostTime: CMTime(seconds: baseSeconds + 2.0, preferredTimescale: 600)
        )
        recorder.appendVideoFrame(droppedFrame)

        // Resume after 5.0 seconds pause and feed 15 more frames.
        let resumeTime = CMTime(seconds: baseSeconds + 5.30, preferredTimescale: 600)
        recorder.resumeRecording(at: resumeTime)
        for i in 0..<15 {
            let pts = CMTime(seconds: baseSeconds + 5.30 + Double(i) / 60.0, preferredTimescale: 600)
            let frame = try compositor.renderFrame(
                scene: scene,
                globalLayers: [],
                resolution: .fhd1080p60,
                input: input,
                hostTime: pts
            )
            recorder.appendVideoFrame(frame)
            try await Task.sleep(for: .milliseconds(20))
        }

        let result = try await recorder.stopRecording()

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.fileURL.path))
        XCTAssertGreaterThan(result.fileSizeBytes, 1_000)

        // Duration should reflect ~0.55s of active recording, NOT the 5-second pause gap.
        XCTAssertGreaterThan(result.durationSeconds, 0.3)
        XCTAssertLessThan(result.durationSeconds, 2.0)

        // Inspect written .mov tracks via AVURLAsset.
        let asset = AVURLAsset(url: result.fileURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)

        if let vTrack = videoTracks.first {
            let naturalSize = try await vTrack.load(.naturalSize)
            XCTAssertEqual(Int(naturalSize.width), 1920)
            XCTAssertEqual(Int(naturalSize.height), 1080)
        }

        // Verify .draft UploadQueueItem was persisted with profile defaults & explicit privacyStatus.
        let savedQueue = try await store.loadUploadQueue()
        XCTAssertEqual(savedQueue.count, 1)
        XCTAssertEqual(savedQueue.first?.id, result.queueItem.id)
        XCTAssertEqual(savedQueue.first?.status, .draft)
        XCTAssertEqual(savedQueue.first?.privacyStatus, .unlisted)
        XCTAssertEqual(savedQueue.first?.categoryID, "28")
        XCTAssertEqual(savedQueue.first?.description, "Recorded with CamSlamm")
        XCTAssertEqual(savedQueue.first?.tags, ["macos", "camslamm"])
    }

    // MARK: - Helpers

    private func makeSolidPixelBuffer(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8
    ) throws -> SendablePixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let pb = buffer else {
            throw CompositorError.pixelBufferAllocationFailed(status)
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let rowStart = y * bytesPerRow
                for x in 0..<width {
                    let px = rowStart + x * 4
                    ptr[px] = b
                    ptr[px + 1] = g
                    ptr[px + 2] = r
                    ptr[px + 3] = 255
                }
            }
        }
        return SendablePixelBuffer(pixelBuffer: pb, hostTime: .zero)
    }

    private func countBrightPixels(in pixelBuffer: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0 }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        var count = 0
        // Sample grid across canvas for fast verification
        for y in stride(from: 0, to: height, by: 16) {
            let row = y * bytesPerRow
            for x in stride(from: 0, to: width, by: 16) {
                let px = row + x * 4
                let b = Int(ptr[px])
                let g = Int(ptr[px + 1])
                let r = Int(ptr[px + 2])
                if r + g + b > 30 {
                    count += 1
                }
            }
        }
        return count
    }

    func testCurrentSceneLayersCompositeAboveGlobalLayers() throws {
        let compositor = SceneCompositor()

        // Global ("Show in All Scenes") red square covering the center of the canvas
        let globalRed = VideoLayer(
            name: "Global Red",
            sourceType: .shape(fillColorHex: "#FF0000FF"),
            frame: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
            zIndex: 99
        )
        // Current Scene blue square overlapping the exact same center region (even with lower zIndex)
        let sceneBlue = VideoLayer(
            name: "Scene Blue",
            sourceType: .shape(fillColorHex: "#0000FFFF"),
            frame: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
            zIndex: 1
        )
        let scene = Scene(
            name: "Composite Test",
            sourceMode: .videoFile,
            layers: [sceneBlue]
        )

        let output = try compositor.renderFrame(
            scene: scene,
            globalLayers: [globalRed],
            resolution: .fhd1080p60,
            input: CompositorFrameInput()
        )

        // Sample the center pixel (BGRA): blue channel should dominate red channel
        CVPixelBufferLockBaseAddress(output.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(output.pixelBuffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(output.pixelBuffer))
        let width = CVPixelBufferGetWidth(output.pixelBuffer)
        let height = CVPixelBufferGetHeight(output.pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(output.pixelBuffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let centerOffset = (height / 2) * bytesPerRow + (width / 2) * 4
        let b = Int(ptr[centerOffset])
        let r = Int(ptr[centerOffset + 2])
        XCTAssertGreaterThan(b, 200, "Current Scene blue layer should render above Global red layer")
        XCTAssertLessThan(r, 50, "Global red layer should be occluded by Current Scene blue layer")
    }
}
