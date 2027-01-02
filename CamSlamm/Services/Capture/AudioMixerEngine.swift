import AVFoundation
import CoreMedia
import Foundation
import os

public enum AudioSourceKind: Sendable, Equatable {
    case microphone(deviceID: String)
    case systemAudio
    case videoLayer(layerID: UUID)
    case soundEffects

    public var key: String {
        switch self {
        case .microphone(let deviceID): return "mic:\(deviceID)"
        case .systemAudio: return "system"
        case .videoLayer(let layerID): return "video:\(layerID.uuidString)"
        case .soundEffects: return "sfx"
        }
    }
}

public struct MixedAudioBlock: Sendable {
    /// Interleaved 48 kHz stereo Float32 samples.
    public let interleavedSamples: [Float]
    public let frameCount: Int
    public let hostTime: CMTime
    public let masterLevel: AudioMeterLevel
    public let sourceLevels: [String: AudioMeterLevel]
    public let feedbackStatus: FeedbackDetector.Status

    public init(
        interleavedSamples: [Float],
        frameCount: Int,
        hostTime: CMTime,
        masterLevel: AudioMeterLevel,
        sourceLevels: [String: AudioMeterLevel],
        feedbackStatus: FeedbackDetector.Status
    ) {
        self.interleavedSamples = interleavedSamples
        self.frameCount = frameCount
        self.hostTime = hostTime
        self.masterLevel = masterLevel
        self.sourceLevels = sourceLevels
        self.feedbackStatus = feedbackStatus
    }
}

public struct AudioMixerSnapshot: Sendable, Equatable {
    public let masterLevel: AudioMeterLevel
    public let sourceLevels: [String: AudioMeterLevel]
    public let feedbackStatus: FeedbackDetector.Status

    public static let empty = AudioMixerSnapshot(
        masterLevel: .silence,
        sourceLevels: [:],
        feedbackStatus: .clear
    )
}

/// Converts arbitrary incoming audio `CMSampleBuffer`s (from USB mics or ScreenCaptureKit)
/// into CamSlamm's canonical 48 kHz interleaved stereo Float32 format.
public enum AudioSampleBufferConverter {
    public static func extractCanonicalStereoFloat32(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard CMSampleBufferIsValid(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }

        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0, asbd.mFormatID == kAudioFormatLinearPCM else { return nil }

        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels > 0 else { return nil }

        let bufferCount = isNonInterleaved ? channels : 1
        let abl = AudioBufferList.allocate(maximumBuffers: bufferCount)
        defer { free(abl.unsafeMutablePointer) }

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: abl.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: bufferCount),
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        // Decode raw PCM into stereo interleaved Float32 at the source sample rate first.
        let stereoAtSourceRate = decodeToStereoFloat32(
            bufferList: abl,
            asbd: asbd,
            frameCount: numFrames,
            isNonInterleaved: isNonInterleaved
        )

        if abs(asbd.mSampleRate - AudioCanonicalFormat.sampleRate) < 1.0 {
            return stereoAtSourceRate
        }

        return resampleStereoLinear(
            stereoAtSourceRate,
            fromRate: asbd.mSampleRate,
            toRate: AudioCanonicalFormat.sampleRate
        )
    }

    private static func decodeToStereoFloat32(
        bufferList: UnsafeMutableAudioBufferListPointer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int,
        isNonInterleaved: Bool
    ) -> [Float] {
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = Int(asbd.mBitsPerChannel)
        var out = [Float](repeating: 0, count: frameCount * 2)

        if isNonInterleaved {
            guard bufferList.count >= 1, let ch0Data = bufferList[0].mData else { return out }
            let ch1Data = (bufferList.count > 1) ? (bufferList[1].mData ?? ch0Data) : ch0Data

            if isFloat && bits == 32 {
                let lPtr = ch0Data.assumingMemoryBound(to: Float.self)
                let rPtr = ch1Data.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    out[i * 2] = lPtr[i]
                    out[i * 2 + 1] = rPtr[i]
                }
            } else if !isFloat && bits == 16 {
                let scale: Float = 1.0 / Float(Int16.max)
                let lPtr = ch0Data.assumingMemoryBound(to: Int16.self)
                let rPtr = ch1Data.assumingMemoryBound(to: Int16.self)
                for i in 0..<frameCount {
                    out[i * 2] = Float(lPtr[i]) * scale
                    out[i * 2 + 1] = Float(rPtr[i]) * scale
                }
            } else if !isFloat && bits == 32 {
                let scale: Float = 1.0 / Float(Int32.max)
                let lPtr = ch0Data.assumingMemoryBound(to: Int32.self)
                let rPtr = ch1Data.assumingMemoryBound(to: Int32.self)
                for i in 0..<frameCount {
                    out[i * 2] = Float(lPtr[i]) * scale
                    out[i * 2 + 1] = Float(rPtr[i]) * scale
                }
            }
        } else {
            guard bufferList.count >= 1, let data = bufferList[0].mData else { return out }
            if isFloat && bits == 32 {
                let ptr = data.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    let l = ptr[i * channels]
                    let r = channels > 1 ? ptr[i * channels + 1] : l
                    out[i * 2] = l
                    out[i * 2 + 1] = r
                }
            } else if !isFloat && bits == 16 {
                let scale: Float = 1.0 / Float(Int16.max)
                let ptr = data.assumingMemoryBound(to: Int16.self)
                for i in 0..<frameCount {
                    let l = Float(ptr[i * channels]) * scale
                    let r = channels > 1 ? Float(ptr[i * channels + 1]) * scale : l
                    out[i * 2] = l
                    out[i * 2 + 1] = r
                }
            } else if !isFloat && bits == 32 {
                let scale: Float = 1.0 / Float(Int32.max)
                let ptr = data.assumingMemoryBound(to: Int32.self)
                for i in 0..<frameCount {
                    let l = Float(ptr[i * channels]) * scale
                    let r = channels > 1 ? Float(ptr[i * channels + 1]) * scale : l
                    out[i * 2] = l
                    out[i * 2 + 1] = r
                }
            }
        }

        return out
    }

    private static func resampleStereoLinear(_ input: [Float], fromRate: Double, toRate: Double) -> [Float] {
        let inFrames = input.count / 2
        guard inFrames > 1, fromRate > 0, toRate > 0 else { return input }
        let ratio = fromRate / toRate
        let outFrames = max(1, Int(round(Double(inFrames) / ratio)))
        var out = [Float](repeating: 0, count: outFrames * 2)

        for i in 0..<outFrames {
            let pos = Double(i) * ratio
            let idx0 = min(Int(pos), inFrames - 1)
            let idx1 = min(idx0 + 1, inFrames - 1)
            let frac = Float(pos - Double(idx0))

            let l0 = input[idx0 * 2]
            let r0 = input[idx0 * 2 + 1]
            let l1 = input[idx1 * 2]
            let r1 = input[idx1 * 2 + 1]

            out[i * 2] = l0 + (l1 - l0) * frac
            out[i * 2 + 1] = r0 + (r1 - r0) * frac
        }
        return out
    }
}

/// Real-time multi-source audio mixer combining USB mics, ScreenCaptureKit system audio,
/// and unmuted video playback layers with drift compensation, dB metering, and feedback detection.
public final class AudioMixerEngine: Sendable {
    private final class ChannelSlot: @unchecked Sendable {
        let kind: AudioSourceKind
        let ringBuffer: AudioRingBuffer
        let resampler: AudioDriftResampler
        let echoCanceller: SoftwareEchoCanceller?
        var gain: Float
        var isMuted: Bool
        var softwareEchoCancellationEnabled: Bool
        var scratch: [Float] = []

        init(
            kind: AudioSourceKind,
            gain: Float = 1.0,
            isMuted: Bool = false,
            softwareEchoCancellationEnabled: Bool = false
        ) {
            self.kind = kind
            self.ringBuffer = AudioRingBuffer()
            self.resampler = AudioDriftResampler()
            if case .microphone = kind {
                self.echoCanceller = SoftwareEchoCanceller()
            } else {
                self.echoCanceller = nil
            }
            self.gain = gain
            self.isMuted = isMuted
            self.softwareEchoCancellationEnabled = softwareEchoCancellationEnabled
        }
    }

    private struct MixerState: @unchecked Sendable {
        var channels: [String: ChannelSlot] = [:]
        var masterGain: Float = 1.0
        var isMasterMuted: Bool = false
        var isRunning: Bool = false
        var mixTimer: DispatchSourceTimer?
        var monitorEngine: AVAudioEngine?
        var monitorRingBuffer = AudioRingBuffer()
        var isMonitoringEnabled: Bool = false
        var previewOnlySourceKeys: Set<String> = []
        var isPreviewCueToHeadphonesEnabled: Bool = false
        var onMixedAudioBlock: (@Sendable (MixedAudioBlock) -> Void)?
        var onSnapshotUpdated: (@Sendable (AudioMixerSnapshot) -> Void)?
        var latestSnapshot: AudioMixerSnapshot = .empty
    }

    private let state = OSAllocatedUnfairLock(initialState: MixerState())
    private let mixQueue = DispatchQueue(label: "com.camslamm.audio.mixer", qos: .userInteractive)
    public let feedbackDetector: FeedbackDetector

    public func updateMasterMix(gain: Float, isMuted: Bool) {
        let clamped = max(0.0, min(2.0, gain))
        state.withLock { st in
            st.masterGain = clamped
            st.isMasterMuted = isMuted
        }
    }

    public init(feedbackDetector: FeedbackDetector = FeedbackDetector()) {
        self.feedbackDetector = feedbackDetector
    }

    public var latestSnapshot: AudioMixerSnapshot {
        state.withLock { $0.latestSnapshot }
    }

    public func setCallbacks(
        onMixedAudioBlock: (@Sendable (MixedAudioBlock) -> Void)? = nil,
        onSnapshotUpdated: (@Sendable (AudioMixerSnapshot) -> Void)? = nil
    ) {
        state.withLock { st in
            st.onMixedAudioBlock = onMixedAudioBlock
            st.onSnapshotUpdated = onSnapshotUpdated
        }
    }

    public func registerSource(_ kind: AudioSourceKind, gain: Float = 1.0, isMuted: Bool = false) {
        state.withLock { st in
            let key = kind.key
            if let existing = st.channels[key] {
                existing.gain = gain
                existing.isMuted = isMuted
            } else {
                st.channels[key] = ChannelSlot(kind: kind, gain: gain, isMuted: isMuted)
            }
        }
    }

    public func unregisterSource(_ kind: AudioSourceKind) {
        _ = state.withLock { st in
            st.channels.removeValue(forKey: kind.key)
        }
    }

    public func updateGain(_ gain: Float, isMuted: Bool, for kind: AudioSourceKind) {
        state.withLock { st in
            guard let slot = st.channels[kind.key] else { return }
            slot.gain = max(0.0, min(2.0, gain))
            slot.isMuted = isMuted
        }
    }

    /// Enables or disables full-48 kHz software reference AEC on a microphone channel
    /// (used automatically for Bluetooth mics, multi-mic setups, and VPIO fallbacks).
    public func setSoftwareEchoCancellation(enabled: Bool, for kind: AudioSourceKind) {
        state.withLock { st in
            let slot: ChannelSlot
            if let existing = st.channels[kind.key] {
                slot = existing
            } else {
                let created = ChannelSlot(kind: kind)
                st.channels[kind.key] = created
                slot = created
            }
            if slot.softwareEchoCancellationEnabled != enabled {
                slot.softwareEchoCancellationEnabled = enabled
                slot.echoCanceller?.reset()
            }
        }
    }

    public func isSoftwareEchoCancellationEnabled(for kind: AudioSourceKind) -> Bool {
        state.withLock { st in
            st.channels[kind.key]?.softwareEchoCancellationEnabled ?? false
        }
    }

    /// Applies a `Scene`'s audio mix configuration cleanly across active mic and system audio channels.
    public func applySceneAudioConfig(
        micConfigs: [AudioSourceMixConfig],
        includeSystemAudio: Bool,
        systemAudioGain: Float
    ) {
        state.withLock { st in
            for config in micConfigs {
                let kind = AudioSourceKind.microphone(deviceID: config.id)
                if let slot = st.channels[kind.key] {
                    slot.gain = max(0.0, min(2.0, config.gain))
                    slot.isMuted = config.isMuted
                } else {
                    st.channels[kind.key] = ChannelSlot(kind: kind, gain: config.gain, isMuted: config.isMuted)
                }
            }

            let sysKey = AudioSourceKind.systemAudio.key
            if let sysSlot = st.channels[sysKey] {
                sysSlot.gain = max(0.0, min(2.0, systemAudioGain))
                sysSlot.isMuted = !includeSystemAudio
            } else if includeSystemAudio {
                st.channels[sysKey] = ChannelSlot(kind: .systemAudio, gain: systemAudioGain, isMuted: false)
            }
        }
    }

    /// Ingests an audio `CMSampleBuffer` from a capture session or ScreenCaptureKit stream.
    public func ingestSampleBuffer(_ sampleBuffer: CMSampleBuffer, source: AudioSourceKind) {
        guard let stereo = AudioSampleBufferConverter.extractCanonicalStereoFloat32(from: sampleBuffer) else {
            return
        }
        let hostTime = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        ingestInterleavedStereo(stereo, source: source, hostTimeSeconds: hostTime)
    }

    /// Ingests canonical 48 kHz interleaved stereo Float32 samples directly into the source's ring buffer.
    public func ingestInterleavedStereo(
        _ samples: [Float],
        source: AudioSourceKind,
        hostTimeSeconds: Double = 0
    ) {
        let slot: ChannelSlot? = state.withLock { st in
            if let existing = st.channels[source.key] {
                return existing
            }
            let created = ChannelSlot(kind: source)
            st.channels[source.key] = created
            return created
        }
        slot?.ringBuffer.write(interleavedStereo: samples, hostTimeSeconds: hostTimeSeconds)
    }

    /// Mixes one deterministic block (default 480 frames = 10 ms at 48 kHz) from all registered sources.
    public func mixNextBlock(
        frameCount: Int = 480,
        hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())
    ) -> MixedAudioBlock {
        let channels = AudioCanonicalFormat.channelCount
        let sampleCount = frameCount * channels
        var master = [Float](repeating: 0, count: sampleCount)
        var farEndReference = [Float](repeating: 0, count: sampleCount)
        var sourceLevels: [String: AudioMeterLevel] = [:]

        var systemEnergySum: Float = 0
        var systemActive = false
        var unmutedMicEnergySum: Float = 0
        var hasUnmutedMic = false

        let (slotSnapshots, previewOnlyKeys, cuePreviewToHeadphones): (
            [(slot: ChannelSlot, gain: Float, isMuted: Bool, useSoftwareAEC: Bool)],
            Set<String>,
            Bool
        ) = state.withLock { st in
            (
                st.channels.values.map { ($0, $0.gain, $0.isMuted, $0.softwareEchoCancellationEnabled) },
                st.previewOnlySourceKeys,
                st.isPreviewCueToHeadphonesEnabled
            )
        }
        let hasPreviewCue = cuePreviewToHeadphones && !previewOnlyKeys.isEmpty
        var previewCue = hasPreviewCue ? [Float](repeating: 0, count: sampleCount) : []

        // Pass 1: Mix non-microphone playback sources (System Audio, Video Layers, Sound Effects)
        // and build the digital far-end reference signal for Software Reference AEC.
        // Sources in `previewOnlyKeys` are NEVER added to `master` (recorded live feed);
        // they are optionally routed only to the headphone `previewCue` bus.
        for item in slotSnapshots {
            if case .microphone = item.slot.kind { continue }
            let slot = item.slot
            slot.resampler.pullResampled(from: slot.ringBuffer, outputFrameCount: frameCount, into: &slot.scratch)

            let effectiveGain: Float = item.isMuted ? 0.0 : item.gain
            var sumSquares: Float = 0
            var peakAbs: Float = 0
            let isPreviewOnly = previewOnlyKeys.contains(slot.kind.key)

            for i in 0..<sampleCount {
                let sample = slot.scratch[i] * effectiveGain
                let absVal = abs(sample)
                if absVal > peakAbs { peakAbs = absVal }
                sumSquares += sample * sample
                if isPreviewOnly {
                    if hasPreviewCue {
                        previewCue[i] += sample
                    }
                } else {
                    master[i] += sample
                    farEndReference[i] += sample
                }
            }

            let rms = sqrtf(sumSquares / Float(max(1, sampleCount)))
            sourceLevels[slot.kind.key] = AudioMeterLevel.fromLinear(rms: rms, peak: peakAbs)

            if !isPreviewOnly, case .systemAudio = slot.kind, !item.isMuted {
                systemActive = true
                systemEnergySum += sumSquares
            }
        }

        // Pass 2: Mix microphone sources, running full-48 kHz Software Reference AEC when enabled.
        for item in slotSnapshots {
            guard case .microphone = item.slot.kind else { continue }
            let slot = item.slot
            slot.resampler.pullResampled(from: slot.ringBuffer, outputFrameCount: frameCount, into: &slot.scratch)

            if item.useSoftwareAEC, let echoCanceller = slot.echoCanceller {
                echoCanceller.process(
                    micInterleavedStereo: &slot.scratch,
                    referenceInterleavedStereo: farEndReference,
                    frameCount: frameCount
                )
            }

            let effectiveGain: Float = item.isMuted ? 0.0 : item.gain
            var sumSquares: Float = 0
            var peakAbs: Float = 0

            for i in 0..<sampleCount {
                let sample = slot.scratch[i] * effectiveGain
                let absVal = abs(sample)
                if absVal > peakAbs { peakAbs = absVal }
                sumSquares += sample * sample
                master[i] += sample
            }

            let rms = sqrtf(sumSquares / Float(max(1, sampleCount)))
            sourceLevels[slot.kind.key] = AudioMeterLevel.fromLinear(rms: rms, peak: peakAbs)

            if !item.isMuted {
                hasUnmutedMic = true
                unmutedMicEnergySum += sumSquares
            }
        }

        // Apply master gain / mute, gentle soft-clipping limiter above 0.90 linear (~ -0.9 dBFS), and compute master meter.
        let masterScale: Float = state.withLock { st in
            st.isMasterMuted ? 0.0 : max(0.0, min(2.0, st.masterGain))
        }
        var masterSumSquares: Float = 0
        var masterPeak: Float = 0
        for i in 0..<sampleCount {
            let scaled = master[i] * masterScale
            let limited = softLimit(scaled)
            master[i] = limited
            let absVal = abs(limited)
            if absVal > masterPeak { masterPeak = absVal }
            masterSumSquares += limited * limited
        }
        let masterRMS = sqrtf(masterSumSquares / Float(max(1, sampleCount)))
        let masterLevel = AudioMeterLevel.fromLinear(rms: masterRMS, peak: masterPeak)

        let systemRMS = sqrtf(systemEnergySum / Float(max(1, sampleCount)))
        let micRMS = sqrtf(unmutedMicEnergySum / Float(max(1, sampleCount)))
        let feedbackStatus = feedbackDetector.pushEnvelopeBin(
            systemRMS: systemRMS,
            micRMS: micRMS,
            systemAudioActive: systemActive && hasUnmutedMic
        )

        let finalSourceLevels = sourceLevels
        let block = MixedAudioBlock(
            interleavedSamples: master,
            frameCount: frameCount,
            hostTime: hostTime,
            masterLevel: masterLevel,
            sourceLevels: finalSourceLevels,
            feedbackStatus: feedbackStatus
        )

        let (callback, snapshotCallback, shouldMonitorLive, monitorBuffer) = state.withLock { st in
            st.latestSnapshot = AudioMixerSnapshot(
                masterLevel: masterLevel,
                sourceLevels: finalSourceLevels,
                feedbackStatus: feedbackStatus
            )
            return (st.onMixedAudioBlock, st.onSnapshotUpdated, st.isMonitoringEnabled, st.monitorRingBuffer)
        }

        if shouldMonitorLive && hasPreviewCue {
            var blended = [Float](repeating: 0, count: sampleCount)
            for i in 0..<sampleCount {
                blended[i] = softLimit(master[i] + previewCue[i])
            }
            monitorBuffer.write(interleavedStereo: blended, hostTimeSeconds: CMTimeGetSeconds(hostTime))
        } else if shouldMonitorLive {
            monitorBuffer.write(interleavedStereo: master, hostTimeSeconds: CMTimeGetSeconds(hostTime))
        } else if hasPreviewCue {
            var cuedOnly = [Float](repeating: 0, count: sampleCount)
            for i in 0..<sampleCount {
                cuedOnly[i] = softLimit(previewCue[i])
            }
            monitorBuffer.write(interleavedStereo: cuedOnly, hostTimeSeconds: CMTimeGetSeconds(hostTime))
        }

        callback?(block)
        snapshotCallback?(AudioMixerSnapshot(
            masterLevel: masterLevel,
            sourceLevels: finalSourceLevels,
            feedbackStatus: feedbackStatus
        ))

        return block
    }

    /// Starts the 10 ms real-time master mix clock.
    public func start() {
        state.withLock { st in
            guard !st.isRunning else { return }
            st.isRunning = true

            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: mixQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                _ = self?.mixNextBlock(frameCount: 480)
            }
            st.mixTimer = timer
            timer.resume()
        }
    }

    public func stop() {
        let engineToStop: AVAudioEngine? = state.withLockUnchecked { st in
            st.isRunning = false
            st.mixTimer?.cancel()
            st.mixTimer = nil
            st.isMonitoringEnabled = false
            let eng = st.monitorEngine
            st.monitorEngine = nil
            return eng
        }
        engineToStop?.stop()
    }

    /// Enables optional headphone monitoring through `AVAudioEngine` (output only; capture stays per-device).
    public func setHeadphoneMonitoring(enabled: Bool, assumeHeadphonesConnected: Bool = true) throws {
        feedbackDetector.setHeadphonelessMonitoringEnabled(enabled && !assumeHeadphonesConnected)
        state.withLock { st in
            st.isMonitoringEnabled = enabled
        }
        try syncMonitorEngineOutput()
    }

    /// Configures which audio sources belong exclusively to Preview Mode (never mixed into the recorded live feed)
    /// and whether those preview-only sources should be cued to headphones.
    public func setPreviewAudioRouting(
        previewOnlySourceKeys: Set<String>,
        cueToHeadphones: Bool,
        startOutputEngine: Bool = true
    ) throws {
        state.withLock { st in
            st.previewOnlySourceKeys = previewOnlySourceKeys
            st.isPreviewCueToHeadphonesEnabled = cueToHeadphones
        }
        if startOutputEngine {
            try syncMonitorEngineOutput()
        }
    }

    /// Reads interleaved stereo samples currently queued in the headphone monitor buffer (for unit testing).
    public func readMonitorBufferForTesting(frameCount: Int) -> [Float] {
        let monitorBuffer = state.withLock { $0.monitorRingBuffer }
        var out = [Float](repeating: 0, count: frameCount * AudioCanonicalFormat.channelCount)
        _ = monitorBuffer.read(frameCount: frameCount, into: &out)
        return out
    }

    private func syncMonitorEngineOutput() throws {
        let (needsOutput, alreadyRunning, engineToStop, monitorBuffer) = state.withLockUnchecked { st -> (Bool, Bool, AVAudioEngine?, AudioRingBuffer) in
            let needs = st.isMonitoringEnabled || (st.isPreviewCueToHeadphonesEnabled && !st.previewOnlySourceKeys.isEmpty)
            if !needs {
                let eng = st.monitorEngine
                st.monitorEngine = nil
                st.monitorRingBuffer.reset()
                return (false, false, eng, st.monitorRingBuffer)
            }
            if st.monitorEngine != nil {
                return (true, true, nil, st.monitorRingBuffer)
            }
            st.monitorRingBuffer.reset()
            return (true, false, nil, st.monitorRingBuffer)
        }

        if let engineToStop {
            engineToStop.stop()
        }
        guard needsOutput, !alreadyRunning else { return }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioCanonicalFormat.sampleRate,
            channels: AVAudioChannelCount(AudioCanonicalFormat.channelCount),
            interleaved: false
        ) else { return }

        let engine = AVAudioEngine()
        let sourceNode = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let frames = Int(frameCount)
            var temp = [Float](repeating: 0, count: frames * 2)
            _ = monitorBuffer.read(frameCount: frames, into: &temp)

            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            if abl.count >= 2,
               let left = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let right = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<frames {
                    left[i] = temp[i * 2]
                    right[i] = temp[i * 2 + 1]
                }
            }
            return noErr
        }

        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: format)
        try engine.start()

        state.withLockUnchecked { st in
            st.monitorEngine = engine
        }
    }

    /// Creates a `CMSampleBuffer` from a `MixedAudioBlock` ready for `AVAssetWriterInput` (Module 2).
    public static func makeCMSampleBuffer(from block: MixedAudioBlock) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: AudioCanonicalFormat.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else { return nil }

        let byteCount = block.interleavedSamples.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard bbStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = block.interleavedSamples.withUnsafeBytes { rawBytes -> OSStatus in
            guard let base = rawBytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(AudioCanonicalFormat.sampleRate)),
            presentationTimeStamp: block.hostTime,
            decodeTimeStamp: .invalid
        )
        var sampleSize = 8
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: block.frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr else { return nil }
        return sampleBuffer
    }

    private func softLimit(_ sample: Float) -> Float {
        let threshold: Float = 0.90
        let absVal = abs(sample)
        if absVal <= threshold {
            return sample
        }
        let sign: Float = sample >= 0 ? 1.0 : -1.0
        let excess = absVal - threshold
        // Smoothly asymptotically approaches 1.0 without harsh digital clipping.
        return sign * (threshold + (1.0 - threshold) * tanhf(excess / (1.0 - threshold)))
    }
}
