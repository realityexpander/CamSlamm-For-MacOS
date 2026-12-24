import CoreGraphics
import CoreImage
import CoreMedia
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CamSlamm

final class Module1CaptureTests: XCTestCase {

    // MARK: - AudioRingBuffer

    func testRingBufferWriteReadAndWrapAround() {
        let ring = AudioRingBuffer(capacityFrames: 100)

        // Write 70 stereo frames (140 floats)
        let chunk1 = (0..<140).map { Float($0) }
        let written1 = ring.write(interleavedStereo: chunk1, hostTimeSeconds: 1.0)
        XCTAssertEqual(written1, 70)
        XCTAssertEqual(ring.availableFrames, 70)

        // Read 50 frames (100 floats)
        var out1: [Float] = []
        let read1 = ring.read(frameCount: 50, into: &out1)
        XCTAssertEqual(read1, 50)
        XCTAssertEqual(out1[0], 0)
        XCTAssertEqual(out1[99], 99)
        XCTAssertEqual(ring.availableFrames, 20)

        // Write 60 more frames -> forces wrap-around past capacity 100
        let chunk2 = (0..<120).map { Float(1000 + $0) }
        let written2 = ring.write(interleavedStereo: chunk2, hostTimeSeconds: 2.0)
        XCTAssertEqual(written2, 60)
        XCTAssertEqual(ring.availableFrames, 80)

        // Read all 80 frames: 20 remaining from chunk1 + 60 from chunk2
        var out2: [Float] = []
        let read2 = ring.read(frameCount: 80, into: &out2)
        XCTAssertEqual(read2, 80)
        XCTAssertEqual(out2[0], 100) // frame 50 of chunk1
        XCTAssertEqual(out2[39], 139)
        XCTAssertEqual(out2[40], 1000) // frame 0 of chunk2
        XCTAssertEqual(out2[159], 1119)
        XCTAssertEqual(ring.availableFrames, 0)
    }

    func testRingBufferOverrunAndUnderrun() {
        let ring = AudioRingBuffer(capacityFrames: 64)
        let oversized = (0..<200).map { Float($0) } // 100 frames > 64 cap
        let written = ring.write(interleavedStereo: oversized)
        XCTAssertEqual(written, 64)
        XCTAssertEqual(ring.availableFrames, 64)
        XCTAssertGreaterThan(ring.overrunCount, 0)

        // Read 80 frames (64 available + 16 zero-filled)
        var out: [Float] = []
        let read = ring.read(frameCount: 80, into: &out)
        XCTAssertEqual(read, 64)
        XCTAssertEqual(ring.underrunCount, 1)
        // Newest 64 frames kept -> started at sample index (100 - 64) * 2 = 72
        XCTAssertEqual(out[0], 72)
        // Trailing 16 frames must be zero-filled
        XCTAssertEqual(out[128], 0)
        XCTAssertEqual(out[159], 0)
    }

    // MARK: - AudioDriftResampler

    func testDriftResamplerClampsWithinHalfPercent() {
        let ring = AudioRingBuffer(capacityFrames: 10_000)
        let resampler = AudioDriftResampler(targetFillFrames: 960, maxDriftFraction: 0.005)

        // Overfill buffer far above target -> rate ratio should increase but clamp at 1.005
        let surplus = [Float](repeating: 0.25, count: 6_000 * 2)
        ring.write(interleavedStereo: surplus)

        var out: [Float] = []
        for _ in 0..<5 {
            resampler.pullResampled(from: ring, outputFrameCount: 480, into: &out)
        }
        XCTAssertGreaterThan(resampler.currentRateRatio, 1.0)
        XCTAssertLessThanOrEqual(resampler.currentRateRatio, 1.005)

        // Starved buffer -> emits silence cleanly without NaN
        ring.reset()
        resampler.reset()
        resampler.pullResampled(from: ring, outputFrameCount: 480, into: &out)
        XCTAssertTrue(out.allSatisfy { $0 == 0 })
    }

    // MARK: - FeedbackDetector

    func testFeedbackDetectorTriggersOnDelayedCorrelatedSignalAndClears() {
        let detector = FeedbackDetector()

        // Generate a fluctuating system audio envelope and a mic envelope lagged by 80 ms (8 bins).
        let totalBins = 320 // 3.2 seconds at 10 ms/bin
        let lagBins = 8
        var sysEnv = [Float](repeating: 0, count: totalBins)
        for i in 0..<totalBins {
            let t = Float(i) * 0.01
            sysEnv[i] = 0.08 + 0.06 * sinf(t * 9.0) + 0.03 * cosf(t * 23.0)
        }

        var finalStatus = FeedbackDetector.Status.clear
        for i in 0..<totalBins {
            let micVal: Float = (i >= lagBins) ? (sysEnv[i - lagBins] * 0.6) : 0.01
            finalStatus = detector.pushEnvelopeBin(
                systemRMS: sysEnv[i],
                micRMS: micVal,
                systemAudioActive: true
            )
        }

        XCTAssertTrue(finalStatus.isFeedbackDetected)
        XCTAssertGreaterThan(finalStatus.peakCorrelation, 0.65)
        XCTAssertEqual(finalStatus.estimatedLagMilliseconds, 80.0, accuracy: 15.0)

        // Disabling system audio clears warning immediately.
        let cleared = detector.pushEnvelopeBin(systemRMS: 0, micRMS: 0.05, systemAudioActive: false)
        XCTAssertFalse(cleared.isFeedbackDetected)
    }

    func testFeedbackDetectorDoesNotTriggerOnUncorrelatedSignals() {
        let detector = FeedbackDetector()
        var status = FeedbackDetector.Status.clear
        for i in 0..<300 {
            let t = Float(i) * 0.01
            let sysVal = 0.08 + 0.05 * sinf(t * 5.0)
            // Orthogonal / unrelated modulation
            let micVal = 0.08 + 0.05 * cosf(t * 37.0)
            status = detector.pushEnvelopeBin(systemRMS: sysVal, micRMS: micVal, systemAudioActive: true)
        }
        XCTAssertFalse(status.isFeedbackDetected)
    }

    func testFeedbackDetectorHeadphonelessMonitoringWarning() {
        let detector = FeedbackDetector()
        detector.setHeadphonelessMonitoringEnabled(true)
        XCTAssertTrue(detector.currentStatus.isFeedbackDetected)

        detector.setHeadphonelessMonitoringEnabled(false)
        XCTAssertFalse(detector.currentStatus.isFeedbackDetected)
    }

    // MARK: - AudioMixerEngine & SampleBuffer Round-Trip

    func testAudioMixerCombinesSourcesAppliesSoftLimiterAndRoundTripsSampleBuffer() {
        let mixer = AudioMixerEngine()
        let mic1 = AudioSourceKind.microphone(deviceID: "usb-mic-1")
        let mic2 = AudioSourceKind.microphone(deviceID: "usb-mic-2")

        mixer.registerSource(mic1, gain: 1.0, isMuted: false)
        mixer.registerSource(mic2, gain: 1.0, isMuted: true) // muted
        mixer.registerSource(.systemAudio, gain: 0.5, isMuted: false)

        // Feed 1440 frames (~30 ms) so drift resampler has plenty of headroom.
        let mic1Samples = [Float](repeating: 0.7, count: 1440 * 2)
        let mic2Samples = [Float](repeating: 0.9, count: 1440 * 2)
        let sysSamples = [Float](repeating: 0.8, count: 1440 * 2)

        mixer.ingestInterleavedStereo(mic1Samples, source: mic1)
        mixer.ingestInterleavedStereo(mic2Samples, source: mic2)
        mixer.ingestInterleavedStereo(sysSamples, source: .systemAudio)

        let block = mixer.mixNextBlock(frameCount: 480)
        XCTAssertEqual(block.frameCount, 480)
        XCTAssertEqual(block.interleavedSamples.count, 960)

        // Muted mic2 should report silence; mic1 + 0.5*sys = 1.1 -> soft-limited below 1.0.
        XCTAssertEqual(block.sourceLevels[mic2.key]?.rmsDB, -96.0)
        XCTAssertGreaterThan(block.masterLevel.normalizedRMS, 0.9)
        XCTAssertTrue(block.interleavedSamples.allSatisfy { abs($0) <= 1.0 })

        // Round-trip via CMSampleBuffer
        guard let sampleBuffer = AudioMixerEngine.makeCMSampleBuffer(from: block) else {
            XCTFail("Expected valid CMSampleBuffer")
            return
        }
        guard let extracted = AudioSampleBufferConverter.extractCanonicalStereoFloat32(from: sampleBuffer) else {
            XCTFail("Expected extracted stereo samples")
            return
        }
        XCTAssertEqual(extracted.count, block.interleavedSamples.count)
        XCTAssertEqual(extracted[0], block.interleavedSamples[0], accuracy: 1e-5)
    }

    // MARK: - Animated GIF Loader

    func testAnimatedGIFLoaderDecodesMultiFrameTimings() throws {
        let gifData = try makeSyntheticAnimatedGIF(frameDelays: [0.05, 0.10, 0.15])
        let asset = try AnimatedGIFLoader.load(from: gifData)

        guard case .animatedGIF(let gif) = asset else {
            XCTFail("Expected .animatedGIF asset")
            return
        }

        XCTAssertEqual(gif.frames.count, 3)
        XCTAssertEqual(gif.totalDuration, 0.30, accuracy: 0.02)
        XCTAssertNotNil(gif.frame(at: 0.01))
        XCTAssertNotNil(gif.frame(at: 0.08))
        XCTAssertNotNil(gif.frame(at: 0.25))
        // Loop wrap-around beyond totalDuration
        XCTAssertNotNil(gif.frame(at: 0.32))
    }

    // MARK: - TextLayerRenderer

    func testTextLayerRendererProducesCachedCIImage() {
        let renderer = TextLayerRenderer()
        XCTAssertNotNil(TextLayerRenderer.parseHexColor("#FF00AA"))
        XCTAssertNotNil(TextLayerRenderer.parseHexColor("#000000AA"))
        XCTAssertNil(TextLayerRenderer.parseHexColor("invalid"))

        let style = TextOverlayStyle(
            fontName: "HelveticaNeue-Bold",
            fontSize: 42,
            textColorHex: "#FFFFFF",
            backgroundColorHex: "#112233CC",
            isLowerThird: true
        )
        let rendered1 = renderer.render(content: "Host Name — CamSlamm", style: style)
        XCTAssertNotNil(rendered1)
        XCTAssertGreaterThan(rendered1?.image.extent.width ?? 0, 50)
        XCTAssertGreaterThan(rendered1?.image.extent.height ?? 0, 20)

        let rendered2 = renderer.render(content: "Host Name — CamSlamm", style: style)
        XCTAssertEqual(rendered1?.image.extent, rendered2?.image.extent)
    }

    // MARK: - Synthetic GIF Test Helper

    private func makeSyntheticAnimatedGIF(frameDelays: [Double]) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.gif.identifier as CFString,
            frameDelays.count,
            nil
        ) else {
            throw MediaLoaderError.unreadableImageSource
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProperties as CFDictionary)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        for (idx, delay) in frameDelays.enumerated() {
            guard let ctx = CGContext(
                data: nil,
                width: 16,
                height: 16,
                bitsPerComponent: 8,
                bytesPerRow: 16 * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                throw MediaLoaderError.unreadableImageData
            }
            let r = CGFloat(idx == 0 ? 1 : 0)
            let g = CGFloat(idx == 1 ? 1 : 0)
            let b = CGFloat(idx == 2 ? 1 : 0)
            ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            guard let cgImage = ctx.makeImage() else {
                throw MediaLoaderError.unreadableImageData
            }
            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFUnclampedDelayTime: delay
                ]
            ]
            CGImageDestinationAddImage(dest, cgImage, frameProps as CFDictionary)
        }

        guard CGImageDestinationFinalize(dest) else {
            throw MediaLoaderError.unreadableImageData
        }
        return data as Data
    }
}
