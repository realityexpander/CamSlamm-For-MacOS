import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Observation
import os

public enum CameraCaptureError: Error, Sendable {
    case deviceNotFound(String)
    case permissionDenied
    case cannotAddInput(String)
    case cannotAddOutput(String)
}

/// Manages simultaneous capture from built-in and external USB webcams using one isolated
/// `AVCaptureSession` per camera outputting `kCVPixelFormatType_32BGRA`.
@Observable
@MainActor
public final class CameraCaptureManager {
    public private(set) var availableCameras: [CameraDeviceInfo] = []
    public private(set) var activeCameraIDs: Set<String> = []
    public private(set) var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    public private(set) var lastErrorMessage: String?

    private static let supportedDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .continuityCamera,
        .external
    ]

    /// Thread-safe latest frame store keyed by `AVCaptureDevice.uniqueID` for 60fps compositor reads.
    public let frameStore = LatestFrameStore<String, SendablePixelBuffer>()

    private struct RuntimeResources: @unchecked Sendable {
        var sessions: [String: CameraSessionHandle] = [:]
        var observers: [NSObjectProtocol] = []
    }

    @ObservationIgnored private nonisolated let resources = OSAllocatedUnfairLock(initialState: RuntimeResources())

    public init() {
        refreshDevices()
        installDeviceObservers()
    }

    deinit {
        let (observers, sessions) = resources.withLockUnchecked { res -> ([NSObjectProtocol], [CameraSessionHandle]) in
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
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    @discardableResult
    public func requestPermissionAndRefresh() async -> Bool {
        let granted = await Self.requestPermissionIfNeeded()
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        refreshDevices()
        return granted
    }

    public func refreshDevices() {
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.supportedDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        let devices = discovery.devices.map { device in
            CameraDeviceInfo(
                id: device.uniqueID,
                name: device.localizedName,
                isExternal: device.deviceType == .external || device.deviceType == .continuityCamera
            )
        }
        availableCameras = devices

        // Tear down sessions whose USB camera was unplugged.
        let presentIDs = Set(devices.map(\.id))
        let removedIDs = activeCameraIDs.subtracting(presentIDs)
        for removedID in removedIDs {
            stopCamera(deviceID: removedID)
        }
    }

    public func startCamera(deviceID: String) async throws {
        let alreadyRunning = resources.withLock { $0.sessions[deviceID] != nil }
        guard !alreadyRunning else { return }

        guard await Self.requestPermissionIfNeeded() else {
            lastErrorMessage = "Camera permission is denied."
            throw CameraCaptureError.permissionDenied
        }

        guard let device = findVideoDevice(uniqueID: deviceID) else {
            lastErrorMessage = "Camera \(deviceID) was not found."
            throw CameraCaptureError.deviceNotFound(deviceID)
        }

        let handle = try CameraSessionHandle(
            device: device,
            frameStore: frameStore
        )
        resources.withLock { $0.sessions[deviceID] = handle }
        activeCameraIDs.insert(deviceID)
        lastErrorMessage = nil
        handle.start()
    }

    public func stopCamera(deviceID: String) {
        guard let handle = resources.withLock({ $0.sessions.removeValue(forKey: deviceID) }) else { return }
        handle.stop()
        activeCameraIDs.remove(deviceID)
        frameStore.removeFrame(for: deviceID)
    }

    public func stopAllCameras() {
        let ids = resources.withLock { Array($0.sessions.keys) }
        for id in ids {
            stopCamera(deviceID: id)
        }
    }

    /// Synchronizes running camera sessions to match the exact set of required device IDs.
    public func syncActiveCameras(requiredDeviceIDs: Set<String>) async {
        let toStop = activeCameraIDs.subtracting(requiredDeviceIDs)
        for id in toStop {
            stopCamera(deviceID: id)
        }

        let toStart = requiredDeviceIDs.subtracting(activeCameraIDs)
        for id in toStart {
            do {
                try await startCamera(deviceID: id)
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    /// Captures a single clean frame from the specified camera (used by AI Thumbnail Generator).
    public func latestFrame(for deviceID: String) -> SendablePixelBuffer? {
        frameStore.frame(for: deviceID)
    }

    // MARK: - Private

    private func findVideoDevice(uniqueID: String) -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.supportedDeviceTypes,
            mediaType: .video,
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

/// Encapsulates a single camera's `AVCaptureSession`, queue, and sample buffer delegate.
private final class CameraSessionHandle: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let deviceID: String
    private let session: AVCaptureSession
    private let sessionQueue: DispatchQueue
    private let outputQueue: DispatchQueue
    private let frameStore: LatestFrameStore<String, SendablePixelBuffer>

    init(
        device: AVCaptureDevice,
        frameStore: LatestFrameStore<String, SendablePixelBuffer>
    ) throws {
        self.deviceID = device.uniqueID
        self.session = AVCaptureSession()
        self.sessionQueue = DispatchQueue(label: "com.camslamm.camera.session.\(device.uniqueID)", qos: .userInitiated)
        self.outputQueue = DispatchQueue(label: "com.camslamm.camera.output.\(device.uniqueID)", qos: .userInteractive)
        self.frameStore = frameStore

        super.init()

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw CameraCaptureError.cannotAddInput(device.uniqueID)
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        guard session.canAddOutput(output) else {
            throw CameraCaptureError.cannotAddOutput(device.uniqueID)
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
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
        let wrapped = SendablePixelBuffer(pixelBuffer: pixelBuffer, hostTime: hostTime)
        frameStore.update(wrapped, for: deviceID)
    }
}
