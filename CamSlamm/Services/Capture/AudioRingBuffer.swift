import Foundation
import os

/// Canonical internal audio format for CamSlamm's real-time audio mixer.
public enum AudioCanonicalFormat {
    public static let sampleRate: Double = 48_000
    public static let channelCount: Int = 2
    /// Default target buffering latency (20 ms = 960 stereo frames at 48 kHz).
    public static let defaultTargetLatencyFrames: Int = 960
    /// Default ring buffer capacity (500 ms = 24,000 stereo frames at 48 kHz).
    public static let defaultRingCapacityFrames: Int = 24_000
}

/// Real-time stereo Float32 interleaved ring buffer backed by an unfair lock.
/// Keeps latency bounded by discarding oldest frames on overrun and zero-filling on underrun.
public final class AudioRingBuffer: Sendable {
    private struct Storage: @unchecked Sendable {
        var samples: [Float] // capacityFrames * 2
        let capacityFrames: Int
        var readFrame: Int = 0
        var writeFrame: Int = 0
        var availableFrames: Int = 0
        var lastWriteHostTimeSeconds: Double = 0
        var overrunCount: Int = 0
        var underrunCount: Int = 0

        init(capacityFrames: Int) {
            self.capacityFrames = max(1, capacityFrames)
            self.samples = [Float](repeating: 0, count: self.capacityFrames * AudioCanonicalFormat.channelCount)
        }
    }

    private let state: OSAllocatedUnfairLock<Storage>
    public let capacityFrames: Int

    public init(capacityFrames: Int = AudioCanonicalFormat.defaultRingCapacityFrames) {
        let safeCapacity = max(64, capacityFrames)
        self.capacityFrames = safeCapacity
        self.state = OSAllocatedUnfairLock(initialState: Storage(capacityFrames: safeCapacity))
    }

    public var availableFrames: Int {
        state.withLock { $0.availableFrames }
    }

    public var fillRatio: Double {
        state.withLock { Double($0.availableFrames) / Double($0.capacityFrames) }
    }

    public var lastWriteHostTimeSeconds: Double {
        state.withLock { $0.lastWriteHostTimeSeconds }
    }

    public var overrunCount: Int {
        state.withLock { $0.overrunCount }
    }

    public var underrunCount: Int {
        state.withLock { $0.underrunCount }
    }

    /// Writes interleaved stereo Float32 samples into the ring buffer.
    /// If more frames arrive than free space allows, oldest unread frames are dropped to prevent drift pile-up.
    @discardableResult
    public func write(interleavedStereo: UnsafeBufferPointer<Float>, hostTimeSeconds: Double = 0) -> Int {
        let channels = AudioCanonicalFormat.channelCount
        let totalInputFrames = interleavedStereo.count / channels
        guard totalInputFrames > 0, let baseAddress = interleavedStereo.baseAddress else { return 0 }

        return state.withLockUnchecked { storage in
            let cap = storage.capacityFrames

            // If input alone exceeds capacity, only keep the newest `cap` frames.
            let framesToWrite: Int
            let startFrameOffset: Int
            if totalInputFrames > cap {
                startFrameOffset = totalInputFrames - cap
                framesToWrite = cap
                storage.overrunCount += 1
            } else {
                startFrameOffset = 0
                framesToWrite = totalInputFrames
            }

            let freeFrames = cap - storage.availableFrames
            if framesToWrite > freeFrames {
                let dropFrames = framesToWrite - freeFrames
                storage.readFrame = (storage.readFrame + dropFrames) % cap
                storage.availableFrames -= dropFrames
                storage.overrunCount += 1
            }

            let firstChunkFrames = min(framesToWrite, cap - storage.writeFrame)
            let secondChunkFrames = framesToWrite - firstChunkFrames

            storage.samples.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                let srcPtr = baseAddress.advanced(by: startFrameOffset * channels)

                dstBase.advanced(by: storage.writeFrame * channels)
                    .update(from: srcPtr, count: firstChunkFrames * channels)

                if secondChunkFrames > 0 {
                    dstBase.update(
                        from: srcPtr.advanced(by: firstChunkFrames * channels),
                        count: secondChunkFrames * channels
                    )
                }
            }

            storage.writeFrame = (storage.writeFrame + framesToWrite) % cap
            storage.availableFrames += framesToWrite
            if hostTimeSeconds > 0 {
                storage.lastWriteHostTimeSeconds = hostTimeSeconds
            }
            return framesToWrite
        }
    }

    @discardableResult
    public func write(interleavedStereo: [Float], hostTimeSeconds: Double = 0) -> Int {
        interleavedStereo.withUnsafeBufferPointer { ptr in
            write(interleavedStereo: ptr, hostTimeSeconds: hostTimeSeconds)
        }
    }

    /// Reads up to `frameCount` stereo frames into `destination`.
    /// Any shortfall is zero-filled so the real-time audio callback never outputs garbage.
    /// Returns the number of actual frames read before any zero-fill.
    @discardableResult
    public func read(frameCount: Int, into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        let channels = AudioCanonicalFormat.channelCount
        let requestedFrames = min(frameCount, destination.count / channels)
        guard requestedFrames > 0, let dstBase = destination.baseAddress else { return 0 }

        return state.withLockUnchecked { storage in
            let cap = storage.capacityFrames
            let framesToRead = min(requestedFrames, storage.availableFrames)

            if framesToRead > 0 {
                let firstChunkFrames = min(framesToRead, cap - storage.readFrame)
                let secondChunkFrames = framesToRead - firstChunkFrames

                storage.samples.withUnsafeBufferPointer { src in
                    guard let srcBase = src.baseAddress else { return }
                    dstBase.update(
                        from: srcBase.advanced(by: storage.readFrame * channels),
                        count: firstChunkFrames * channels
                    )
                    if secondChunkFrames > 0 {
                        dstBase.advanced(by: firstChunkFrames * channels)
                            .update(from: srcBase, count: secondChunkFrames * channels)
                    }
                }

                storage.readFrame = (storage.readFrame + framesToRead) % cap
                storage.availableFrames -= framesToRead
            }

            if framesToRead < requestedFrames {
                let missingSamples = (requestedFrames - framesToRead) * channels
                dstBase.advanced(by: framesToRead * channels).initialize(repeating: 0, count: missingSamples)
                storage.underrunCount += 1
            }

            return framesToRead
        }
    }

    @discardableResult
    public func read(frameCount: Int, into destination: inout [Float]) -> Int {
        let requiredSamples = frameCount * AudioCanonicalFormat.channelCount
        if destination.count < requiredSamples {
            destination = [Float](repeating: 0, count: requiredSamples)
        }
        return destination.withUnsafeMutableBufferPointer { ptr in
            read(frameCount: frameCount, into: ptr)
        }
    }

    public func reset() {
        state.withLock { storage in
            storage.readFrame = 0
            storage.writeFrame = 0
            storage.availableFrames = 0
            storage.lastWriteHostTimeSeconds = 0
            storage.overrunCount = 0
            storage.underrunCount = 0
        }
    }
}
