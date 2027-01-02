import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

// MARK: - Hardware H.264 Live Video Encoder (VideoToolbox)

public struct EncodedVideoPacket: Sendable {
    public let avccData: Data
    public let sps: Data?
    public let pps: Data?
    public let isKeyframe: Bool
    public let timestampMs: UInt32
    public let compositionTimeOffsetMs: Int32
}

/// Hardware-accelerated `VTCompressionSession` H.264 encoder configured for low-latency live RTMP streaming
/// (2-second keyframe interval, no B-frames, dynamic on-the-fly bitrate updates for ABR).
public final class HardwareH264StreamEncoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private let width: Int32
    private let height: Int32
    private let fps: Int32
    private let keyframeIntervalSeconds: Int32
    private let onEncodedPacket: @Sendable (EncodedVideoPacket) -> Void
    private var baseHostTimeSeconds: Double?
    private let encodeQueue = DispatchQueue(label: "com.camslamm.streaming.h264", qos: .userInitiated)
    private var isStopped: Bool = false

    public init(
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int,
        keyframeIntervalSeconds: Int = 2,
        onEncodedPacket: @escaping @Sendable (EncodedVideoPacket) -> Void
    ) throws {
        self.width = Int32(max(2, width - (width % 2)))
        self.height = Int32(max(2, height - (height % 2)))
        self.fps = Int32(max(15, fps))
        self.keyframeIntervalSeconds = Int32(max(1, keyframeIntervalSeconds))
        self.onEncodedPacket = onEncodedPacket

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        var createdSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: self.width,
            height: self.height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &createdSession
        )
        guard status == noErr, let vtSession = createdSession else {
            throw LiveStreamError.videoEncoderFailed("VTCompressionSessionCreate failed (OSStatus \(status))")
        }

        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: self.fps))
        VTSessionSetProperty(
            vtSession,
            key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
            value: NSNumber(value: self.fps * self.keyframeIntervalSeconds)
        )
        VTSessionSetProperty(
            vtSession,
            key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            value: NSNumber(value: Double(self.keyframeIntervalSeconds))
        )

        self.session = vtSession
        applyBitrateProperties(session: vtSession, bitrateKbps: bitrateKbps)
        VTCompressionSessionPrepareToEncodeFrames(vtSession)
    }

    deinit {
        invalidateSync()
    }

    public func encode(pixelBuffer: CVPixelBuffer, hostTime: CMTime, forceKeyframe: Bool = false) {
        let sendable = SendablePixelBuffer(pixelBuffer: pixelBuffer, hostTime: hostTime)
        encodeQueue.async { [weak self] in
            guard let self, !self.isStopped, let vtSession = self.session else { return }

            let hostSec = CMTimeGetSeconds(sendable.hostTime)
            if self.baseHostTimeSeconds == nil {
                self.baseHostTimeSeconds = hostSec
            }
            let relativeSec = max(0, hostSec - (self.baseHostTimeSeconds ?? hostSec))
            let pts = CMTime(seconds: relativeSec, preferredTimescale: 1000)
            let duration = CMTime(value: 1000, timescale: self.fps * 1000)
            let frameProps: CFDictionary? = forceKeyframe
                ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
                : nil

            let callback = self.onEncodedPacket
            let tsMs = UInt32(min(Double(UInt32.max), (relativeSec * 1000.0).rounded()))

            VTCompressionSessionEncodeFrame(
                vtSession,
                imageBuffer: sendable.pixelBuffer,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer else { return }
                Self.handleEncodedSampleBuffer(sampleBuffer, timestampMs: tsMs, onEncodedPacket: callback)
            }
        }
    }

    /// Dynamically updates H.264 target bitrate on the fly without tearing down the encoder (for ABR).
    public func updateBitrateKbps(_ bitrateKbps: Int) {
        encodeQueue.async { [weak self] in
            guard let self, !self.isStopped, let vtSession = self.session else { return }
            self.applyBitrateProperties(session: vtSession, bitrateKbps: bitrateKbps)
        }
    }

    public func stop() {
        encodeQueue.sync {
            invalidateSync()
        }
    }

    private func invalidateSync() {
        isStopped = true
        guard let vtSession = session else { return }
        session = nil
        VTCompressionSessionCompleteFrames(vtSession, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(vtSession)
    }

    private func applyBitrateProperties(session: VTCompressionSession, bitrateKbps: Int) {
        let clampedKbps = max(500, min(25_000, bitrateKbps))
        let bitsPerSecond = clampedKbps * 1000
        let bytesPerSecondLimit = Int(Double(bitsPerSecond) * 1.25 / 8.0)
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_AverageBitRate,
            value: NSNumber(value: bitsPerSecond)
        )
        let dataRateLimits: [NSNumber] = [NSNumber(value: bytesPerSecondLimit), NSNumber(value: 1)]
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: dataRateLimits as CFArray
        )
    }

    private static func handleEncodedSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        timestampMs: UInt32,
        onEncodedPacket: @Sendable (EncodedVideoPacket) -> Void
    ) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        var spsData: Data?
        var ppsData: Data?
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsLen: Int = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsLen,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            ) == noErr, let spsPtr, spsLen > 0 {
                spsData = Data(bytes: spsPtr, count: spsLen)
            }

            var ppsPtr: UnsafePointer<UInt8>?
            var ppsLen: Int = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 1,
                parameterSetPointerOut: &ppsPtr,
                parameterSetSizeOut: &ppsLen,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            ) == noErr, let ppsPtr, ppsLen > 0 {
                ppsData = Data(bytes: ppsPtr, count: ppsLen)
            }
        }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 else {
            return
        }

        let avcc = Data(bytes: dataPointer, count: totalLength)
        onEncodedPacket(
            EncodedVideoPacket(
                avccData: avcc,
                sps: spsData,
                pps: ppsData,
                isKeyframe: isKeyframe,
                timestampMs: timestampMs,
                compositionTimeOffsetMs: 0
            )
        )
    }
}

// MARK: - Hardware AAC-LC Live Audio Encoder (AudioToolbox)

public struct EncodedAudioPacket: Sendable {
    public let rawAACData: Data
    public let timestampMs: UInt32
}

/// Converts 48 kHz interleaved Float32 stereo `MixedAudioBlock`s into 1024-sample AAC-LC packets via `AudioConverter`.
public final class HardwareAACStreamEncoder: @unchecked Sendable {
    private final class InputBufferContext {
        var samples: [Float] = []
        var consumed: Bool = false
    }

    private var converter: AudioConverterRef?
    private let sampleRate: Double = 48_000
    private let channels: UInt32 = 2
    private let framesPerAACPacket: Int = 1024
    private var pcmQueue: [Float] = []
    private var baseHostTimeSeconds: Double?
    private var emittedSamples: Int64 = 0
    private let encodeQueue = DispatchQueue(label: "com.camslamm.streaming.aac", qos: .userInitiated)
    private let onEncodedPacket: @Sendable (EncodedAudioPacket) -> Void
    private var isStopped: Bool = false

    public init(
        bitrateKbps: Int = 160,
        onEncodedPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) throws {
        self.onEncodedPacket = onEncodedPacket

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var conv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard status == noErr, let created = conv else {
            throw LiveStreamError.audioEncoderFailed("AudioConverterNew failed (OSStatus \(status))")
        }

        var bitrate = UInt32(max(96, min(256, bitrateKbps)) * 1000)
        AudioConverterSetProperty(
            created,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &bitrate
        )

        self.converter = created
    }

    deinit {
        invalidateSync()
    }

    public func encode(block: MixedAudioBlock) {
        let samples = block.interleavedSamples
        let hostSec = CMTimeGetSeconds(block.hostTime)
        encodeQueue.async { [weak self] in
            guard let self, !self.isStopped, let conv = self.converter else { return }
            if self.baseHostTimeSeconds == nil {
                self.baseHostTimeSeconds = hostSec
            }
            self.pcmQueue.append(contentsOf: samples)

            let neededFloats = self.framesPerAACPacket * Int(self.channels)
            while self.pcmQueue.count >= neededFloats {
                let chunk = Array(self.pcmQueue.prefix(neededFloats))
                self.pcmQueue.removeFirst(neededFloats)
                self.encodeSingleAACFrame(converter: conv, interleavedChunk: chunk)
            }
        }
    }

    public func stop() {
        encodeQueue.sync {
            invalidateSync()
        }
    }

    private func invalidateSync() {
        isStopped = true
        if let conv = converter {
            converter = nil
            AudioConverterDispose(conv)
        }
        pcmQueue.removeAll(keepingCapacity: false)
    }

    private func encodeSingleAACFrame(converter: AudioConverterRef, interleavedChunk: [Float]) {
        let ctx = InputBufferContext()
        ctx.samples = interleavedChunk
        ctx.consumed = false

        var outputBytes = [UInt8](repeating: 0, count: 4096)
        var packetDesc = AudioStreamPacketDescription()
        var outPacketCount: UInt32 = 1

        let status: OSStatus = outputBytes.withUnsafeMutableBytes { outRawPtr in
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: channels,
                    mDataByteSize: UInt32(outRawPtr.count),
                    mData: outRawPtr.baseAddress
                )
            )

            let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()
            return AudioConverterFillComplexBuffer(
                converter,
                HardwareAACStreamEncoder.inputDataProc,
                ctxPtr,
                &outPacketCount,
                &outBufferList,
                &packetDesc
            )
        }

        guard status == noErr, outPacketCount > 0, packetDesc.mDataByteSize > 0 else {
            return
        }

        let start = Int(packetDesc.mStartOffset)
        let length = Int(packetDesc.mDataByteSize)
        guard start >= 0, start + length <= outputBytes.count else { return }

        let aacData = Data(outputBytes[start..<(start + length)])
        let tsMs = UInt32((Double(emittedSamples) / sampleRate * 1000.0).rounded())
        emittedSamples += Int64(framesPerAACPacket)
        onEncodedPacket(EncodedAudioPacket(rawAACData: aacData, timestampMs: tsMs))
    }

    private static let inputDataProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, _, inUserData in
        guard let inUserData else {
            ioNumberDataPackets.pointee = 0
            return -50
        }
        let ctx = Unmanaged<InputBufferContext>.fromOpaque(inUserData).takeUnretainedValue()
        if ctx.consumed || ctx.samples.isEmpty {
            ioNumberDataPackets.pointee = 0
            return 0
        }
        ctx.consumed = true
        let frameCount = UInt32(ctx.samples.count / 2)
        let byteSize = UInt32(ctx.samples.count * MemoryLayout<Float>.size)
        ioNumberDataPackets.pointee = frameCount
        ctx.samples.withUnsafeMutableBytes { rawBuf in
            ioData.pointee.mNumberBuffers = 1
            ioData.pointee.mBuffers.mNumberChannels = 2
            ioData.pointee.mBuffers.mDataByteSize = byteSize
            ioData.pointee.mBuffers.mData = rawBuf.baseAddress
        }
        return noErr
    }
}

// MARK: - Live Streaming Engine (H.264 + AAC + RTMP/RTMPS + ABR + Auto-Reconnect)

/// End-to-end live streaming engine consuming `onLiveFrame` and `onMixedAudioBlock` in parallel with `RecordingEngine`.
/// Supports hardware H.264 + AAC encoding, native RTMP/RTMPS publishing, 2-second ABR bitrate/FPS adaptation,
/// backpressure video frame dropping (never starving audio), and automatic reconnection up to ~60 s.
public final class LiveStreamingEngine: Sendable {
    private final class ActiveStreamSession: @unchecked Sendable {
        let endpoint: RTMPEndpoint
        let streamKey: String
        let encodingProfile: StreamQualityPreset.EncodingProfile
        let isCoRecordingLocal: Bool
        let publisher: RTMPPublisher
        var videoEncoder: HardwareH264StreamEncoder?
        var audioEncoder: HardwareAACStreamEncoder?
        var abr: StreamABRController
        var state: StreamConnectionState = .connecting
        var startTime: TimeInterval?
        var sentVideoHeader: Bool = false
        var sentAudioHeader: Bool = false
        var sentVideoFrames: Int = 0
        var sentAudioFrames: Int = 0
        var droppedFrames: Int = 0
        var lastABRDroppedFrames: Int = 0
        var incomingVideoFrameCounter: Int = 0
        var reconnectAttempt: Int = 0
        let maxReconnectAttempts: Int = 12 // ~60 s total backoff window
        var reconnectWorkItem: DispatchWorkItem?
        var telemetryTimer: DispatchSourceTimer?
        var abrTickCounter: Int = 0
        var lastErrorMessage: String?
        var needsKeyframeAfterReconnect: Bool = false

        init(
            endpoint: RTMPEndpoint,
            streamKey: String,
            encodingProfile: StreamQualityPreset.EncodingProfile,
            isCoRecordingLocal: Bool
        ) {
            self.endpoint = endpoint
            self.streamKey = streamKey
            self.encodingProfile = encodingProfile
            self.isCoRecordingLocal = isCoRecordingLocal
            self.publisher = RTMPPublisher()
            self.abr = StreamABRController(
                ceilingBitrateKbps: encodingProfile.ceilingBitrateKbps,
                floorBitrateKbps: encodingProfile.floorBitrateKbps,
                targetFPS: encodingProfile.targetFPS
            )
        }

        func makeSnapshot() -> StreamStatusSnapshot {
            let elapsed: TimeInterval
            if let start = startTime, state.isLiveOrReconnecting {
                elapsed = max(0, Date().timeIntervalSinceReferenceDate - start)
            } else {
                elapsed = 0
            }
            return StreamStatusSnapshot(
                state: state,
                health: abr.currentHealth,
                elapsedSeconds: elapsed,
                currentVideoBitrateKbps: abr.currentBitrateKbps,
                targetVideoBitrateKbps: encodingProfile.ceilingBitrateKbps,
                effectiveFPS: abr.currentFPS,
                droppedFrames: droppedFrames,
                sentVideoFrames: sentVideoFrames,
                sentAudioFrames: sentAudioFrames,
                sendBufferBytes: publisher.pendingSendBytes,
                estimatedRTTMs: publisher.estimatedRTTMs,
                isCoRecordingLocal: isCoRecordingLocal,
                lastErrorMessage: lastErrorMessage
            )
        }
    }

    private struct EngineState: @unchecked Sendable {
        var session: ActiveStreamSession?
        var onStatusChanged: (@Sendable (StreamStatusSnapshot) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: EngineState())
    private let controlQueue = DispatchQueue(label: "com.camslamm.streaming.control", qos: .userInitiated)

    public init() {}

    public var currentSnapshot: StreamStatusSnapshot {
        state.withLock { $0.session?.makeSnapshot() ?? .idle }
    }

    public func setOnStatusChanged(_ handler: (@Sendable (StreamStatusSnapshot) -> Void)?) {
        state.withLock { $0.onStatusChanged = handler }
    }

    public func startStream(
        serverURL: String,
        streamKey: String,
        outputResolution: VideoResolution,
        config: StreamConfig,
        isCoRecordingLocal: Bool
    ) throws {
        let trimmedKey = streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LiveStreamError.emptyStreamKey
        }
        let endpoint = try RTMPEndpoint.parse(serverURL)
        let profile = config.qualityPreset.resolvedProfile(
            for: outputResolution,
            customVideoBitrateKbps: config.customVideoBitrateKbps,
            audioBitrateKbps: config.audioBitrateKbps
        )

        let alreadyActive = state.withLock { $0.session != nil }
        guard !alreadyActive else {
            throw LiveStreamError.alreadyStreaming
        }

        let session = ActiveStreamSession(
            endpoint: endpoint,
            streamKey: trimmedKey,
            encodingProfile: profile,
            isCoRecordingLocal: isCoRecordingLocal
        )

        session.videoEncoder = try HardwareH264StreamEncoder(
            width: profile.width,
            height: profile.height,
            fps: profile.targetFPS,
            bitrateKbps: profile.ceilingBitrateKbps,
            keyframeIntervalSeconds: profile.keyframeIntervalSeconds
        ) { [weak self, weak session] packet in
            guard let self, let session else { return }
            self.handleEncodedVideo(packet, session: session)
        }

        session.audioEncoder = try HardwareAACStreamEncoder(
            bitrateKbps: profile.audioBitrateKbps
        ) { [weak self, weak session] packet in
            guard let self, let session else { return }
            self.handleEncodedAudio(packet, session: session)
        }

        session.publisher.setOnEvent { [weak self, weak session] event in
            guard let self, let session else { return }
            self.controlQueue.async {
                self.handlePublisherEvent(event, session: session)
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self, weak session] in
            guard let self, let session else { return }
            self.runABRAndTelemetryTick(session: session)
        }
        session.telemetryTimer = timer

        let statusCb = state.withLockUnchecked { st -> (@Sendable (StreamStatusSnapshot) -> Void)? in
            st.session = session
            return st.onStatusChanged
        }

        timer.resume()
        session.publisher.connect(endpoint: endpoint, streamKey: trimmedKey)
        statusCb?(session.makeSnapshot())
    }

    public func stopStream() {
        let (session, statusCb): (ActiveStreamSession?, (@Sendable (StreamStatusSnapshot) -> Void)?) = state.withLockUnchecked { st in
            let s = st.session
            st.session = nil
            return (s, st.onStatusChanged)
        }
        guard let session else {
            statusCb?(.idle)
            return
        }

        session.state = .stopping
        session.reconnectWorkItem?.cancel()
        session.reconnectWorkItem = nil
        session.telemetryTimer?.cancel()
        session.telemetryTimer = nil
        session.publisher.setOnEvent(nil)
        session.videoEncoder?.stop()
        session.audioEncoder?.stop()
        session.publisher.disconnect()
        statusCb?(.idle)
    }

    /// Feeds a live composited GPU frame (strictly `onLiveFrame`, never Preview edits).
    public func appendVideoFrame(_ frame: SendablePixelBuffer) {
        let encodeInfo: (HardwareH264StreamEncoder, Bool)? = state.withLockUnchecked { st in
            guard let session = st.session,
                  session.state == .live,
                  let encoder = session.videoEncoder else {
                return nil
            }
            // Frame-rate pacing when ABR reduces FPS (e.g. 60 -> 30 fps drops every other frame cleanly).
            session.incomingVideoFrameCounter &+= 1
            if session.abr.currentFPS < session.encodingProfile.targetFPS {
                let ratio = max(2, Int(round(Double(session.encodingProfile.targetFPS) / Double(max(1, session.abr.currentFPS)))))
                if session.incomingVideoFrameCounter % ratio != 0 {
                    return nil
                }
            }
            // Hard send-buffer backpressure: drop non-keyframe video frames before socket saturates (audio is never dropped).
            let hardBufferLimit = max(1_500_000, session.abr.currentBitrateKbps * 350)
            if session.publisher.pendingSendBytes > hardBufferLimit && !session.needsKeyframeAfterReconnect {
                session.droppedFrames += 1
                return nil
            }
            let forceKF = session.needsKeyframeAfterReconnect
            if forceKF {
                session.needsKeyframeAfterReconnect = false
            }
            return (encoder, forceKF)
        }

        if let (encoder, forceKF) = encodeInfo {
            encoder.encode(pixelBuffer: frame.pixelBuffer, hostTime: frame.hostTime, forceKeyframe: forceKF)
        }
    }

    /// Feeds a live mixed 48 kHz stereo audio block (never dropped under video congestion).
    public func appendAudioBlock(_ block: MixedAudioBlock) {
        let encoder: HardwareAACStreamEncoder? = state.withLockUnchecked { st in
            guard let session = st.session, session.state == .live else { return nil }
            return session.audioEncoder
        }
        encoder?.encode(block: block)
    }

    // MARK: - Internal Callbacks

    private func handleEncodedVideo(_ packet: EncodedVideoPacket, session: ActiveStreamSession) {
        let shouldSend: Bool = state.withLockUnchecked { st in
            guard st.session === session, session.state == .live, session.publisher.isPublishing else { return false }
            if !session.sentVideoHeader {
                guard packet.isKeyframe, let sps = packet.sps, let pps = packet.pps else {
                    // Wait for first keyframe with SPS/PPS so decoders lock immediately
                    return false
                }
                let seqHeader = FLVMuxer.makeAVCSequenceHeader(sps: sps, pps: pps)
                if !seqHeader.isEmpty {
                    session.publisher.sendVideo(payload: seqHeader, timestampMs: 0)
                    session.sentVideoHeader = true
                }
            }
            session.sentVideoFrames += 1
            return true
        }
        guard shouldSend else { return }
        let flvPayload = FLVMuxer.makeAVCVideoPayload(
            avccData: packet.avccData,
            isKeyframe: packet.isKeyframe,
            compositionTimeOffsetMs: packet.compositionTimeOffsetMs
        )
        session.publisher.sendVideo(payload: flvPayload, timestampMs: packet.timestampMs)
    }

    private func handleEncodedAudio(_ packet: EncodedAudioPacket, session: ActiveStreamSession) {
        let shouldSend: Bool = state.withLockUnchecked { st in
            guard st.session === session, session.state == .live, session.publisher.isPublishing else { return false }
            if !session.sentAudioHeader {
                let seqHeader = FLVMuxer.makeAACSequenceHeader(sampleRate: 48_000, channels: 2)
                session.publisher.sendAudio(payload: seqHeader, timestampMs: 0)
                session.sentAudioHeader = true
            }
            session.sentAudioFrames += 1
            return true
        }
        guard shouldSend else { return }
        let flvPayload = FLVMuxer.makeAACAudioPayload(rawAACFrame: packet.rawAACData)
        session.publisher.sendAudio(payload: flvPayload, timestampMs: packet.timestampMs)
    }

    private func handlePublisherEvent(_ event: RTMPPublisher.Event, session: ActiveStreamSession) {
        let (snapshot, statusCb, encodersToStop): (
            StreamStatusSnapshot?,
            (@Sendable (StreamStatusSnapshot) -> Void)?,
            (HardwareH264StreamEncoder?, HardwareAACStreamEncoder?)?
        ) = state.withLockUnchecked { st in
            guard st.session === session else { return (nil, nil, nil) }
            switch event {
            case .connectedAndPublishing:
                session.state = .live
                if session.startTime == nil {
                    session.startTime = Date().timeIntervalSinceReferenceDate
                }
                session.reconnectAttempt = 0
                session.lastErrorMessage = nil
                session.sentVideoHeader = false
                session.sentAudioHeader = false
                session.needsKeyframeAfterReconnect = true

                let meta = FLVMuxer.makeOnMetaDataPayload(
                    width: session.encodingProfile.width,
                    height: session.encodingProfile.height,
                    videoBitrateKbps: session.abr.currentBitrateKbps,
                    fps: session.abr.currentFPS,
                    audioBitrateKbps: session.encodingProfile.audioBitrateKbps
                )
                session.publisher.sendMetadata(meta)
                return (session.makeSnapshot(), st.onStatusChanged, nil)

            case .failed(let message), .disconnected(let message):
                // If we never connected at all on initial attempt and server rejected publish, fail immediately
                if session.startTime == nil && message.contains("Publish rejected") {
                    session.state = .failed(message)
                    session.lastErrorMessage = message
                    session.telemetryTimer?.cancel()
                    session.telemetryTimer = nil
                    let enc = (session.videoEncoder, session.audioEncoder)
                    session.videoEncoder = nil
                    session.audioEncoder = nil
                    st.session = nil
                    return (session.makeSnapshot(), st.onStatusChanged, enc)
                }

                // Auto-reconnect up to ~60s (12 attempts, max 5s delay)
                if session.reconnectAttempt < session.maxReconnectAttempts {
                    session.reconnectAttempt += 1
                    session.state = .reconnecting(attempt: session.reconnectAttempt, maxAttempts: session.maxReconnectAttempts)
                    session.lastErrorMessage = message
                    let delaySeconds = min(5.0, Double(session.reconnectAttempt) * 1.5)
                    let work = DispatchWorkItem { [weak self, weak session] in
                        guard let self, let session else { return }
                        let stillCurrent = self.state.withLockUnchecked { $0.session === session }
                        guard stillCurrent else { return }
                        session.publisher.connect(endpoint: session.endpoint, streamKey: session.streamKey)
                    }
                    session.reconnectWorkItem?.cancel()
                    session.reconnectWorkItem = work
                    self.controlQueue.asyncAfter(deadline: .now() + delaySeconds, execute: work)
                    return (session.makeSnapshot(), st.onStatusChanged, nil)
                } else {
                    session.state = .failed("Lost connection after \(session.maxReconnectAttempts) reconnect attempts: \(message)")
                    session.lastErrorMessage = message
                    session.telemetryTimer?.cancel()
                    session.telemetryTimer = nil
                    let enc = (session.videoEncoder, session.audioEncoder)
                    session.videoEncoder = nil
                    session.audioEncoder = nil
                    st.session = nil
                    return (session.makeSnapshot(), st.onStatusChanged, enc)
                }
            }
        }
        if let (videoEnc, audioEnc) = encodersToStop {
            videoEnc?.stop()
            audioEnc?.stop()
        }
        if let snapshot {
            statusCb?(snapshot)
        }
    }

    private func runABRAndTelemetryTick(session: ActiveStreamSession) {
        let (snapshot, statusCb, newBitrateToApply): (StreamStatusSnapshot?, (@Sendable (StreamStatusSnapshot) -> Void)?, Int?) = state.withLockUnchecked { st in
            guard st.session === session else { return (nil, nil, nil) }
            var bitrateUpdate: Int? = nil
            session.abrTickCounter &+= 1
            if session.state == .live && session.abrTickCounter % 2 == 0 {
                let droppedDelta = max(0, session.droppedFrames - session.lastABRDroppedFrames)
                session.lastABRDroppedFrames = session.droppedFrames
                let decision = session.abr.evaluate(
                    StreamABRController.Sample(
                        sendBufferBytes: session.publisher.pendingSendBytes,
                        rttMs: session.publisher.estimatedRTTMs,
                        droppedFramesDelta: droppedDelta,
                        elapsedIntervalSeconds: 2.0
                    )
                )
                if decision.didBitrateChange {
                    bitrateUpdate = decision.videoBitrateKbps
                }
            }
            return (session.makeSnapshot(), st.onStatusChanged, bitrateUpdate)
        }

        if let newBitrateToApply {
            session.videoEncoder?.updateBitrateKbps(newBitrateToApply)
        }
        if let snapshot {
            statusCb?(snapshot)
        }
    }
}
