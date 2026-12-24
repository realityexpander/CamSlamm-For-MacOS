import Foundation
import os

/// Compensates for crystal clock drift across independent USB microphones and ScreenCaptureKit audio
/// by smoothly adjusting the fractional consumption rate within ±0.5% to hold ring buffer fill near target latency.
public final class AudioDriftResampler: Sendable {
    private struct State: Sendable {
        let targetFillFrames: Int
        let minRateRatio: Double
        let maxRateRatio: Double
        var currentRateRatio: Double = 1.0
        var integralError: Double = 0.0
        /// Interleaved stereo staging buffer holding unconsumed source samples.
        var staging: [Float] = []
        /// Fractional frame cursor into `staging`.
        var fractionalPosition: Double = 0.0
        /// Scratch buffer reused for ring buffer reads.
        var readScratch: [Float] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(
        targetFillFrames: Int = AudioCanonicalFormat.defaultTargetLatencyFrames,
        maxDriftFraction: Double = 0.005 // ±0.5% per SPEC_v2
    ) {
        let clampedDrift = max(0.0005, min(0.02, maxDriftFraction))
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                targetFillFrames: max(128, targetFillFrames),
                minRateRatio: 1.0 - clampedDrift,
                maxRateRatio: 1.0 + clampedDrift
            )
        )
    }

    /// Current effective resampling rate ratio (`sourceFrames / outputFrames`), clamped to `[0.995, 1.005]`.
    public var currentRateRatio: Double {
        state.withLock { $0.currentRateRatio }
    }

    /// Pulls `outputFrameCount` drift-compensated stereo frames from `ringBuffer` into `output`.
    /// Returns the number of output frames written (always `outputFrameCount`, zero-padded on starvation).
    @discardableResult
    public func pullResampled(
        from ringBuffer: AudioRingBuffer,
        outputFrameCount: Int,
        into output: inout [Float]
    ) -> Int {
        let channels = AudioCanonicalFormat.channelCount
        let requiredSamples = outputFrameCount * channels
        if output.count < requiredSamples {
            output = [Float](repeating: 0, count: requiredSamples)
        }
        guard outputFrameCount > 0 else { return 0 }

        return state.withLockUnchecked { st in
            let available = ringBuffer.availableFrames
            let stagedFrames = st.staging.count / channels
            let totalBuffered = available + max(0, stagedFrames - Int(st.fractionalPosition))

            // If completely starved and no staged samples remain, emit silence cleanly.
            if available == 0 && stagedFrames <= Int(st.fractionalPosition) + 1 {
                for i in 0..<requiredSamples {
                    output[i] = 0
                }
                return outputFrameCount
            }

            // Proportional-Integral controller to steer buffer fill toward targetFillFrames.
            // Positive error (buffer fuller than target) -> consume slightly faster (ratio > 1.0).
            // Negative error (buffer emptier than target) -> consume slightly slower (ratio < 1.0).
            let normalizedError = Double(totalBuffered - st.targetFillFrames) / Double(st.targetFillFrames)
            let kp = 0.0015
            let ki = 0.00005
            st.integralError = max(-10.0, min(10.0, st.integralError + normalizedError))
            let rawRatio = 1.0 + (kp * normalizedError) + (ki * st.integralError)
            st.currentRateRatio = max(st.minRateRatio, min(st.maxRateRatio, rawRatio))

            let step = st.currentRateRatio
            let maxSourceIndexNeeded = Int(ceil(st.fractionalPosition + Double(outputFrameCount) * step)) + 2
            let currentStagedFrames = st.staging.count / channels

            if maxSourceIndexNeeded > currentStagedFrames {
                let neededFrames = maxSourceIndexNeeded - currentStagedFrames
                let framesToPull = min(neededFrames, ringBuffer.availableFrames)
                if framesToPull > 0 {
                    let readFrames = ringBuffer.read(frameCount: framesToPull, into: &st.readScratch)
                    if readFrames > 0 {
                        st.staging.append(contentsOf: st.readScratch[0..<(readFrames * channels)])
                    }
                }
            }

            let availableStagedFrames = st.staging.count / channels
            for outFrame in 0..<outputFrameCount {
                let idx0 = Int(st.fractionalPosition)
                let idx1 = idx0 + 1
                let frac = Float(st.fractionalPosition - Double(idx0))

                if idx1 < availableStagedFrames {
                    let s0L = st.staging[idx0 * channels]
                    let s0R = st.staging[idx0 * channels + 1]
                    let s1L = st.staging[idx1 * channels]
                    let s1R = st.staging[idx1 * channels + 1]

                    output[outFrame * channels] = s0L + (s1L - s0L) * frac
                    output[outFrame * channels + 1] = s0R + (s1R - s0R) * frac
                    st.fractionalPosition += step
                } else if idx0 < availableStagedFrames {
                    output[outFrame * channels] = st.staging[idx0 * channels]
                    output[outFrame * channels + 1] = st.staging[idx0 * channels + 1]
                    st.fractionalPosition += step
                } else {
                    output[outFrame * channels] = 0
                    output[outFrame * channels + 1] = 0
                }
            }

            // Compact consumed frames from staging buffer while preserving fractional remainder.
            let consumedFrames = min(Int(st.fractionalPosition), st.staging.count / channels)
            if consumedFrames > 0 {
                st.staging.removeFirst(consumedFrames * channels)
                st.fractionalPosition -= Double(consumedFrames)
            }

            return outputFrameCount
        }
    }

    public func reset() {
        state.withLock { st in
            st.currentRateRatio = 1.0
            st.integralError = 0.0
            st.staging.removeAll(keepingCapacity: true)
            st.fractionalPosition = 0.0
        }
    }
}
