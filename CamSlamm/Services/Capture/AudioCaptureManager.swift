import AVFoundation
import CoreMedia
import Foundation
import Observation
import os

public enum AudioCaptureError: Error, Sendable {
    case deviceNotFound(String)
    case permissionDenied
    case cannotAddInput(String)
    case cannotAddOutput(String)
}

/// Captures audio simultaneously from multiple independent USB microphones/interfaces
/// using one `AVCaptureSession` + `AVCaptureAudioDataOutput` per mic (no Aggregate Device needed)
/// and forwards sample buffers into `AudioMixerEngine`.
@Observable
@MainActor
public final class AudioCaptureManager {
    public private(set) var availableMicrophones: [AudioDeviceInfo] = []
    public private(set) var activeMicrophoneIDs: Set<String> = []
    public private(set) var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    public private(set) var lastErrorMessage: String?

    @ObservationIgnored public let mixer: AudioMixerEngine

    private struct RuntimeResources: @unchecked Sendable {
        var sessions: [String: MicrophoneSessionHandle] = [:]
        var observers: [NSObjectProtocol] = []
    }

    @ObservationIgnored private nonisolated let resources = OSAllocatedUnfairLock(initialState: RuntimeResources())

    public init(mixer: AudioMixerEngine) {
        self.mixer = mixer
        refreshDevices()
        installDeviceObservers()
    }

    deinit {
        let (observers, sessions) = resources.withLockUnchecked { res -> ([NSObjectProtocol], [MicrophoneSessionHandle]) in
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

    public func startMicrophone(deviceID: String, gain: Float = 1.0, isMuted: Bool = false) async throws {
        let alreadyRunning = resources.withLock { $0.sessions[deviceID] != nil }
        guard !alreadyRunning else {
            mixer.updateGain(gain, isMuted: isMuted, for: .microphone(deviceID: deviceID))
            return
        }

        guard await Self.requestPermissionIfNeeded() else {
            lastErrorMessage = "Microphone permission is denied."
            throw AudioCaptureError.permissionDenied
        }

        guard let device = findAudioDevice(uniqueID: deviceID) else {
            lastErrorMessage = "Microphone \(deviceID) was not found."
            throw AudioCaptureError.deviceNotFound(deviceID)
        }

        mixer.registerSource(.microphone(deviceID: deviceID), gain: gain, isMuted: isMuted)
        let handle = try MicrophoneSessionHandle(device: device, mixer: mixer)
        resources.withLock { $0.sessions[deviceID] = handle }
        activeMicrophoneIDs.insert(deviceID)
        lastErrorMessage = nil
        handle.start()
    }

    public func stopMicrophone(deviceID: String) {
        guard let handle = resources.withLock({ $0.sessions.removeValue(forKey: deviceID) }) else { return }
        handle.stop()
        activeMicrophoneIDs.remove(deviceID)
        mixer.unregisterSource(.microphone(deviceID: deviceID))
    }

    public func stopAllMicrophones() {
        let ids = resources.withLock { Array($0.sessions.keys) }
        for id in ids {
            stopMicrophone(deviceID: id)
        }
    }

    /// Synchronizes active USB microphones and mixer gain/mute settings with a scene's `audioMix`.
    public func syncMicrophones(configs: [AudioSourceMixConfig]) async {
        let desiredIDs = Set(configs.map(\.id))
        let toStop = activeMicrophoneIDs.subtracting(desiredIDs)
        for id in toStop {
            stopMicrophone(deviceID: id)
        }

        for config in configs {
            do {
                try await startMicrophone(deviceID: config.id, gain: config.gain, isMuted: config.isMuted)
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Private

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
private final class MicrophoneSessionHandle: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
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
