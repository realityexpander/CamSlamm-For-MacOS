import AVFoundation
import AudioToolbox
import CoreAudio
import CoreMedia
import Foundation
import Observation
import os

public enum AudioCaptureError: Error, Sendable {
    case deviceNotFound(String)
    case permissionDenied
    case cannotAddInput(String)
    case cannotAddOutput(String)
    case voiceProcessingUnavailable(String)
}

public protocol MicrophoneCaptureHandle: AnyObject, Sendable {
    var echoCancellationEnabled: Bool { get }
    func start()
    func stop()
}

public enum MicrophoneEchoCancellationMode: String, Equatable, Sendable {
    case off
    /// Apple native `VoiceProcessingIO` (cancels all macOS speaker output).
    case nativeVoiceProcessing
    /// Full-48 kHz multi-mic & Bluetooth-safe Software Reference AEC in `AudioMixerEngine`.
    case softwareReference
}

/// Captures audio simultaneously from multiple independent USB/Bluetooth microphones/interfaces
/// using `AVCaptureSession` (raw fidelity + optional 48 kHz Software Reference AEC for Bluetooth
/// and multi-mic setups) or Apple `VoiceProcessingIO` and forwards samples into `AudioMixerEngine`.
@Observable
@MainActor
public final class AudioCaptureManager {
    public typealias CaptureHandleFactory = @MainActor (
        _ deviceID: String,
        _ echoCancellationEnabled: Bool,
        _ mixer: AudioMixerEngine
    ) throws -> any MicrophoneCaptureHandle

    public typealias BluetoothDetector = @MainActor (_ deviceID: String) -> Bool

    public private(set) var availableMicrophones: [AudioDeviceInfo] = []
    public private(set) var activeMicrophoneIDs: Set<String> = []
    /// Device IDs currently running with active Apple `VoiceProcessingIO` Echo Cancellation.
    public private(set) var activeEchoCancellationDeviceIDs: Set<String> = []
    /// Device IDs where Echo Cancellation was requested via VPIO but fell back to 48 kHz Software Reference AEC.
    public private(set) var echoCancellationFallbackDeviceIDs: Set<String> = []
    /// Active echo cancellation backend mode per microphone device ID.
    public private(set) var echoCancellationModes: [String: MicrophoneEchoCancellationMode] = [:]
    public private(set) var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    public private(set) var lastErrorMessage: String?

    @ObservationIgnored public let mixer: AudioMixerEngine
    @ObservationIgnored private let customHandleFactory: CaptureHandleFactory?
    @ObservationIgnored private let customBluetoothDetector: BluetoothDetector?

    private struct RuntimeResources: @unchecked Sendable {
        var sessions: [String: any MicrophoneCaptureHandle] = [:]
        var observers: [NSObjectProtocol] = []
    }

    @ObservationIgnored private nonisolated let resources = OSAllocatedUnfairLock(initialState: RuntimeResources())

    public init(
        mixer: AudioMixerEngine,
        handleFactory: CaptureHandleFactory? = nil,
        bluetoothDetector: BluetoothDetector? = nil
    ) {
        self.mixer = mixer
        self.customHandleFactory = handleFactory
        self.customBluetoothDetector = bluetoothDetector
        refreshDevices()
        installDeviceObservers()
    }

    deinit {
        let (observers, sessions) = resources.withLockUnchecked { res -> ([NSObjectProtocol], [any MicrophoneCaptureHandle]) in
            let obs = res.observers
            let sess = Array(res.sessions.values)
            res.observers.removeAll()
            res.sessions.removeAll()
            return (obs, sess)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        for handle in sessions {
            handle.stop()
        }
    }

    public static func requestPermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    @discardableResult
    public func requestPermissionAndRefresh() async -> Bool {
        let granted = await Self.requestPermissionIfNeeded()
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        refreshDevices()
        return granted
    }

    public func refreshDevices() {
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let devices = discovery.devices.map { device in
            AudioDeviceInfo(
                id: device.uniqueID,
                name: device.localizedName,
                isExternal: device.deviceType == .external
            )
        }
        availableMicrophones = devices

        let presentIDs = Set(devices.map(\.id))
        let removedIDs = activeMicrophoneIDs.subtracting(presentIDs)
        for removedID in removedIDs {
            stopMicrophone(deviceID: removedID)
        }
    }

    public func isBluetoothMicrophone(deviceID: String) -> Bool {
        if let detector = customBluetoothDetector {
            return detector(deviceID)
        }
        return Self.isBluetoothCoreAudioDevice(uid: deviceID)
    }

    public func startMicrophone(
        deviceID: String,
        gain: Float = 1.0,
        isMuted: Bool = false,
        echoCancellationEnabled: Bool = false
    ) async throws {
        let sourceKind = AudioSourceKind.microphone(deviceID: deviceID)
        let desiredMode: MicrophoneEchoCancellationMode
        if !echoCancellationEnabled {
            desiredMode = .off
        } else if isBluetoothMicrophone(deviceID: deviceID) {
            // Bluetooth-safe: never engage VPIO (which downgrades Bluetooth headsets to 8/16 kHz HFP SCO).
            desiredMode = .softwareReference
        } else if activeEchoCancellationDeviceIDs.contains(where: { $0 != deviceID }) {
            // Multi-mic safe: avoid simultaneous macOS VPIO contention across multiple USB mics.
            desiredMode = .softwareReference
        } else {
            desiredMode = .nativeVoiceProcessing
        }

        let existingHandle = resources.withLock { $0.sessions[deviceID] }
        let currentMode = echoCancellationModes[deviceID] ?? .off
        if let existingHandle {
            let alreadySatisfiesMode: Bool
            switch desiredMode {
            case .off:
                alreadySatisfiesMode = (currentMode == .off && !existingHandle.echoCancellationEnabled)
            case .softwareReference:
                alreadySatisfiesMode = (currentMode == .softwareReference && !existingHandle.echoCancellationEnabled)
            case .nativeVoiceProcessing:
                alreadySatisfiesMode = (currentMode == .nativeVoiceProcessing && existingHandle.echoCancellationEnabled)
                    || (currentMode == .softwareReference && echoCancellationFallbackDeviceIDs.contains(deviceID))
            }

            if alreadySatisfiesMode {
                mixer.updateGain(gain, isMuted: isMuted, for: sourceKind)
                return
            }

            // Zero-dropout fast path: toggle Software Reference AEC in-place on an existing raw AVCaptureSession handle.
            if !existingHandle.echoCancellationEnabled && (desiredMode == .softwareReference || desiredMode == .off) {
                let useSoftware = (desiredMode == .softwareReference)
                mixer.setSoftwareEchoCancellation(enabled: useSoftware, for: sourceKind)
                mixer.updateGain(gain, isMuted: isMuted, for: sourceKind)
                echoCancellationModes[deviceID] = desiredMode
                if !useSoftware {
                    echoCancellationFallbackDeviceIDs.remove(deviceID)
                }
                lastErrorMessage = nil
                return
            }

            // Hot-swap capture backend when transitioning to/from native VPIO.
            if let removed = resources.withLock({ $0.sessions.removeValue(forKey: deviceID) }) {
                removed.stop()
            }
            activeEchoCancellationDeviceIDs.remove(deviceID)
            echoCancellationFallbackDeviceIDs.remove(deviceID)
        }

        if customHandleFactory == nil {
            guard await Self.requestPermissionIfNeeded() else {
                lastErrorMessage = "Microphone permission is denied."
                throw AudioCaptureError.permissionDenied
            }
        }

        mixer.registerSource(sourceKind, gain: gain, isMuted: isMuted)

        let handle: any MicrophoneCaptureHandle
        let resolvedMode: MicrophoneEchoCancellationMode
        var didFallback = false

        switch desiredMode {
        case .off:
            handle = try makeCaptureHandle(deviceID: deviceID, echoCancellationEnabled: false)
            resolvedMode = .off
            lastErrorMessage = nil

        case .softwareReference:
            handle = try makeCaptureHandle(deviceID: deviceID, echoCancellationEnabled: false)
            resolvedMode = .softwareReference
            lastErrorMessage = nil

        case .nativeVoiceProcessing:
            do {
                handle = try makeCaptureHandle(deviceID: deviceID, echoCancellationEnabled: true)
                resolvedMode = .nativeVoiceProcessing
                lastErrorMessage = nil
            } catch {
                // Safe fallback: capture at full 48 kHz and engage Software Reference AEC automatically.
                didFallback = true
                handle = try makeCaptureHandle(deviceID: deviceID, echoCancellationEnabled: false)
                resolvedMode = .softwareReference
                lastErrorMessage = nil
            }
        }

        mixer.setSoftwareEchoCancellation(enabled: resolvedMode == .softwareReference, for: sourceKind)

        resources.withLock { $0.sessions[deviceID] = handle }
        activeMicrophoneIDs.insert(deviceID)
        echoCancellationModes[deviceID] = resolvedMode

        if resolvedMode == .nativeVoiceProcessing {
            activeEchoCancellationDeviceIDs.insert(deviceID)
            echoCancellationFallbackDeviceIDs.remove(deviceID)
        } else {
            activeEchoCancellationDeviceIDs.remove(deviceID)
            if didFallback {
                echoCancellationFallbackDeviceIDs.insert(deviceID)
            } else {
                echoCancellationFallbackDeviceIDs.remove(deviceID)
            }
        }
        handle.start()
    }

    public func stopMicrophone(deviceID: String) {
        guard let handle = resources.withLock({ $0.sessions.removeValue(forKey: deviceID) }) else { return }
        handle.stop()
        activeMicrophoneIDs.remove(deviceID)
        activeEchoCancellationDeviceIDs.remove(deviceID)
        echoCancellationFallbackDeviceIDs.remove(deviceID)
        echoCancellationModes.removeValue(forKey: deviceID)
        mixer.unregisterSource(.microphone(deviceID: deviceID))
    }

    public func stopAllMicrophones() {
        let ids = resources.withLock { Array($0.sessions.keys) }
        for id in ids {
            stopMicrophone(deviceID: id)
        }
    }

    /// Synchronizes active USB microphones, mixer gain/mute, and per-mic Echo Cancellation settings.
    public func syncMicrophones(
        configs: [AudioSourceMixConfig],
        echoCancellationByDeviceID: [String: Bool] = [:]
    ) async {
        let desiredIDs = Set(configs.map(\.id))
        let toStop = activeMicrophoneIDs.subtracting(desiredIDs)
        for id in toStop {
            stopMicrophone(deviceID: id)
        }

        for config in configs {
            let aecEnabled = echoCancellationByDeviceID[config.id] ?? false
            do {
                try await startMicrophone(
                    deviceID: config.id,
                    gain: config.gain,
                    isMuted: config.isMuted,
                    echoCancellationEnabled: aecEnabled
                )
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    /// Converts an `AVAudioPCMBuffer` (mono or stereo, Float32, arbitrary sample rate)
    /// into CamSlamm's canonical 48 kHz interleaved stereo Float32 samples.
    public nonisolated static func extractCanonicalStereoFloat32(from buffer: AVAudioPCMBuffer) -> [Float]? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return nil }
        let format = buffer.format
        let channels = Int(format.channelCount)
        guard channels > 0, format.commonFormat == .pcmFormatFloat32 else { return nil }

        var stereo = [Float](repeating: 0, count: frameCount * 2)
        if format.isInterleaved {
            let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            guard let data = abl.first?.mData else { return nil }
            let ptr = data.assumingMemoryBound(to: Float.self)
            for i in 0..<frameCount {
                let l = ptr[i * channels]
                let r = channels > 1 ? ptr[i * channels + 1] : l
                stereo[i * 2] = l
                stereo[i * 2 + 1] = r
            }
        } else if let channelData = buffer.floatChannelData {
            let left = channelData[0]
            let right = channels > 1 ? channelData[1] : channelData[0]
            for i in 0..<frameCount {
                stereo[i * 2] = left[i]
                stereo[i * 2 + 1] = right[i]
            }
        } else {
            return nil
        }

        let sourceRate = format.sampleRate
        if abs(sourceRate - AudioCanonicalFormat.sampleRate) < 1.0 || sourceRate <= 0 {
            return stereo
        }

        let ratio = sourceRate / AudioCanonicalFormat.sampleRate
        let outFrames = max(1, Int(round(Double(frameCount) / ratio)))
        var resampled = [Float](repeating: 0, count: outFrames * 2)
        for i in 0..<outFrames {
            let pos = Double(i) * ratio
            let idx0 = min(Int(pos), frameCount - 1)
            let idx1 = min(idx0 + 1, frameCount - 1)
            let frac = Float(pos - Double(idx0))
            let l0 = stereo[idx0 * 2]
            let r0 = stereo[idx0 * 2 + 1]
            let l1 = stereo[idx1 * 2]
            let r1 = stereo[idx1 * 2 + 1]
            resampled[i * 2] = l0 + (l1 - l0) * frac
            resampled[i * 2 + 1] = r0 + (r1 - r0) * frac
        }
        return resampled
    }

    /// Resolves an `AVCaptureDevice.uniqueID` into its Core Audio `AudioDeviceID`.
    public nonisolated static func resolveCoreAudioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var cfUID: CFString = uid as CFString
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    /// Returns `true` when the Core Audio device uses Bluetooth or Bluetooth LE transport
    /// (so CamSlamm automatically routes it to 48 kHz Software Reference AEC instead of HFP-downgrading VPIO).
    public nonisolated static func isBluetoothCoreAudioDevice(uid: String) -> Bool {
        guard let deviceID = resolveCoreAudioDeviceID(forUID: uid) else { return false }
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        guard status == noErr else { return false }
        return transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    // MARK: - Private

    private func makeCaptureHandle(deviceID: String, echoCancellationEnabled: Bool) throws -> any MicrophoneCaptureHandle {
        if let factory = customHandleFactory {
            return try factory(deviceID, echoCancellationEnabled, mixer)
        }
        guard let device = findAudioDevice(uniqueID: deviceID) else {
            lastErrorMessage = "Microphone \(deviceID) was not found."
            throw AudioCaptureError.deviceNotFound(deviceID)
        }
        if echoCancellationEnabled {
            return try VoiceProcessingMicrophoneHandle(device: device, mixer: mixer)
        } else {
            return try MicrophoneSessionHandle(device: device, mixer: mixer)
        }
    }

    private func findAudioDevice(uniqueID: String) -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return discovery.devices.first(where: { $0.uniqueID == uniqueID })
    }

    private func installDeviceObservers() {
        let connected = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshDevices()
            }
        }
        let disconnected = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshDevices()
            }
        }
        resources.withLockUnchecked { $0.observers = [connected, disconnected] }
    }
}

/// Encapsulates a single microphone's `AVCaptureSession` and `AVCaptureAudioDataOutput` delegate.
private final class MicrophoneSessionHandle: NSObject, MicrophoneCaptureHandle, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let echoCancellationEnabled: Bool = false

    private let source: AudioSourceKind
    private let session: AVCaptureSession
    private let sessionQueue: DispatchQueue
    private let outputQueue: DispatchQueue
    private let mixer: AudioMixerEngine

    init(device: AVCaptureDevice, mixer: AudioMixerEngine) throws {
        self.source = .microphone(deviceID: device.uniqueID)
        self.session = AVCaptureSession()
        self.sessionQueue = DispatchQueue(label: "com.camslamm.mic.session.\(device.uniqueID)", qos: .userInitiated)
        self.outputQueue = DispatchQueue(label: "com.camslamm.mic.output.\(device.uniqueID)", qos: .userInteractive)
        self.mixer = mixer

        super.init()

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw AudioCaptureError.cannotAddInput(device.uniqueID)
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioCanonicalFormat.sampleRate,
            AVNumberOfChannelsKey: AudioCanonicalFormat.channelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        guard session.canAddOutput(output) else {
            throw AudioCaptureError.cannotAddOutput(device.uniqueID)
        }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: outputQueue)
    }

    func start() {
        sessionQueue.async { [self] in
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        mixer.ingestSampleBuffer(sampleBuffer, source: source)
    }
}

/// Captures a specific microphone through Apple's native `VoiceProcessingIO` (`AVAudioEngine`)
/// for system-wide acoustic echo cancellation, with AGC off and minimal ducking of other audio.
private final class VoiceProcessingMicrophoneHandle: MicrophoneCaptureHandle, @unchecked Sendable {
    let echoCancellationEnabled: Bool = true

    private let source: AudioSourceKind
    private let engine: AVAudioEngine
    private let mixer: AudioMixerEngine
    private let lifecycleLock = OSAllocatedUnfairLock(initialState: false)

    init(device: AVCaptureDevice, mixer: AudioMixerEngine) throws {
        self.source = .microphone(deviceID: device.uniqueID)
        self.engine = AVAudioEngine()
        self.mixer = mixer

        let inputNode = engine.inputNode
        do {
            try inputNode.setVoiceProcessingEnabled(true)
        } catch {
            throw AudioCaptureError.voiceProcessingUnavailable(device.uniqueID)
        }

        // Keep Sound Levels gain slider predictable and avoid ducking System Audio / Sound Effects.
        inputNode.isVoiceProcessingAGCEnabled = false
        inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
            enableAdvancedDucking: false,
            duckingLevel: .min
        )

        // Bind the exact Core Audio input device matching AVCaptureDevice.uniqueID.
        if let audioUnit = inputNode.audioUnit,
           var audioDeviceID = Self.resolveAudioDeviceID(forUID: device.uniqueID) {
            let setStatus = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &audioDeviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if setStatus != noErr {
                throw AudioCaptureError.voiceProcessingUnavailable(device.uniqueID)
            }
        }

        // Keep main mixer silent so VPIO never loops mic audio back to speakers.
        engine.mainMixerNode.outputVolume = 0.0

        let tapFormat = inputNode.outputFormat(forBus: 0)
        guard tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw AudioCaptureError.voiceProcessingUnavailable(device.uniqueID)
        }

        let capturedSource = self.source
        let capturedMixer = self.mixer
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let stereo = AudioCaptureManager.extractCanonicalStereoFloat32(from: buffer) else {
                return
            }
            let hostTime = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
            capturedMixer.ingestInterleavedStereo(stereo, source: capturedSource, hostTimeSeconds: hostTime)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AudioCaptureError.voiceProcessingUnavailable(device.uniqueID)
        }
        lifecycleLock.withLock { $0 = true }
    }

    func start() {
        let shouldStart = lifecycleLock.withLock { running -> Bool in
            if running { return false }
            running = true
            return true
        }
        guard shouldStart else { return }
        try? engine.start()
    }

    func stop() {
        let shouldStop = lifecycleLock.withLock { running -> Bool in
            if !running { return false }
            running = false
            return true
        }
        guard shouldStop else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    deinit {
        stop()
    }

    private static func resolveAudioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var cfUID: CFString = uid as CFString
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }
}
