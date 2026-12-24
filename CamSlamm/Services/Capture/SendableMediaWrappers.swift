import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import os

// MARK: - Sendable CoreMedia / CoreImage Wrappers

/// Thread-safe transfer wrapper for a `CVPixelBuffer` and its host-clock presentation timestamp.
/// `CVPixelBuffer` is reference-counted and immutable once handed off by capture/decoder outputs.
public struct SendablePixelBuffer: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let hostTime: CMTime

    public init(pixelBuffer: CVPixelBuffer, hostTime: CMTime) {
        self.pixelBuffer = pixelBuffer
        self.hostTime = hostTime
    }

    public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
}

/// Thread-safe transfer wrapper for an immutable `CIImage` recipe.
public struct SendableCIImage: @unchecked Sendable {
    public let image: CIImage

    public init(image: CIImage) {
        self.image = image
    }
}

/// Low-contention store holding the latest frame per source key for 60fps compositor reads.
public final class LatestFrameStore<Key: Hashable & Sendable, Frame: Sendable>: Sendable {
    private let lock = OSAllocatedUnfairLock<[Key: Frame]>(initialState: [:])

    public init() {}

    public func update(_ frame: Frame, for key: Key) {
        lock.withLock { state in
            state[key] = frame
        }
    }

    public func frame(for key: Key) -> Frame? {
        lock.withLock { state in
            state[key]
        }
    }

    public func removeFrame(for key: Key) {
        _ = lock.withLock { state in
            state.removeValue(forKey: key)
        }
    }

    public func removeAll() {
        lock.withLock { state in
            state.removeAll()
        }
    }

    public var activeKeys: [Key] {
        lock.withLock { Array($0.keys) }
    }
}

// MARK: - Device & Metering Value Types

public struct CameraDeviceInfo: Identifiable, Hashable, Sendable {
    public let id: String // AVCaptureDevice.uniqueID
    public let name: String
    public let isExternal: Bool

    public init(id: String, name: String, isExternal: Bool) {
        self.id = id
        self.name = name
        self.isExternal = isExternal
    }
}

public struct AudioDeviceInfo: Identifiable, Hashable, Sendable {
    public let id: String // AVCaptureDevice.uniqueID
    public let name: String
    public let isExternal: Bool

    public init(id: String, name: String, isExternal: Bool) {
        self.id = id
        self.name = name
        self.isExternal = isExternal
    }
}

public struct AudioMeterLevel: Equatable, Sendable {
    /// Root-mean-square level in dBFS (clamped to `-96.0 ... 0.0`).
    public let rmsDB: Float
    /// Peak sample level in dBFS (clamped to `-96.0 ... 0.0`).
    public let peakDB: Float
    /// Normalized `0.0 ... 1.0` meter fill for UI bars (maps `-60 dBFS ... 0 dBFS`).
    public let normalizedRMS: Float
    /// Normalized `0.0 ... 1.0` peak hold fill for UI bars (maps `-60 dBFS ... 0 dBFS`).
    public let normalizedPeak: Float

    public static let silence = AudioMeterLevel(
        rmsDB: -96,
        peakDB: -96,
        normalizedRMS: 0,
        normalizedPeak: 0
    )

    public init(rmsDB: Float, peakDB: Float, normalizedRMS: Float, normalizedPeak: Float) {
        self.rmsDB = rmsDB
        self.peakDB = peakDB
        self.normalizedRMS = normalizedRMS
        self.normalizedPeak = normalizedPeak
    }

    public static func fromLinear(rms: Float, peak: Float) -> AudioMeterLevel {
        let rmsDB = linearToDecibels(rms)
        let peakDB = linearToDecibels(peak)
        return AudioMeterLevel(
            rmsDB: rmsDB,
            peakDB: peakDB,
            normalizedRMS: normalizeDB(rmsDB),
            normalizedPeak: normalizeDB(peakDB)
        )
    }

    public static func linearToDecibels(_ linear: Float) -> Float {
        guard linear > 0.000_015_85 else { return -96.0 } // ~ -96 dBFS
        return max(-96.0, min(0.0, 20.0 * log10f(linear)))
    }

    public static func normalizeDB(_ db: Float) -> Float {
        let floorDB: Float = -60.0
        guard db > floorDB else { return 0.0 }
        return min(1.0, max(0.0, (db - floorDB) / -floorDB))
    }
}
