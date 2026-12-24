import Foundation
import os

/// Detects likely speaker-to-microphone acoustic feedback/echo when ScreenCaptureKit system audio is active.
/// Implements the SPEC_v2 heuristic:
/// - Cross-correlates system audio RMS envelope against unmuted microphone RMS envelope across 20–250 ms lag.
/// - Raises `isFeedbackDetected` when correlation > 0.65 persists for > 1.5 s, or when headphone-less monitoring is on.
public final class FeedbackDetector: Sendable {
    public struct Configuration: Sendable {
        /// Envelope bin interval in seconds (default 10 ms = 100 Hz).
        public var binDurationSeconds: Double
        /// Sliding correlation window length in bins (default 100 bins = 1.0 s).
        public var windowBins: Int
        /// Minimum lag to test in bins (default 2 = 20 ms).
        public var minLagBins: Int
        /// Maximum lag to test in bins (default 25 = 250 ms).
        public var maxLagBins: Int
        /// Pearson correlation threshold above which acoustic bleed is suspected.
        public var correlationThreshold: Float
        /// Minimum sustained duration (seconds) above threshold before raising the warning icon.
        public var sustainedDurationSeconds: Double
        /// Minimum linear RMS signal floor (~ -50 dBFS) to avoid correlating background noise.
        public var noiseGateRMS: Float

        public init(
            binDurationSeconds: Double = 0.010,
            windowBins: Int = 100,
            minLagBins: Int = 2,
            maxLagBins: Int = 25,
            correlationThreshold: Float = 0.65,
            sustainedDurationSeconds: Double = 1.5,
            noiseGateRMS: Float = 0.003
        ) {
            self.binDurationSeconds = binDurationSeconds
            self.windowBins = windowBins
            self.minLagBins = minLagBins
            self.maxLagBins = maxLagBins
            self.correlationThreshold = correlationThreshold
            self.sustainedDurationSeconds = sustainedDurationSeconds
            self.noiseGateRMS = noiseGateRMS
        }
    }

    public struct Status: Equatable, Sendable {
        public let isFeedbackDetected: Bool
        public let peakCorrelation: Float
        public let estimatedLagMilliseconds: Double

        public static let clear = Status(isFeedbackDetected: false, peakCorrelation: 0, estimatedLagMilliseconds: 0)
    }

    private struct State: Sendable {
        let config: Configuration
        var systemEnvelope: [Float] = []
        var micEnvelope: [Float] = []
        var sustainedAboveThresholdSeconds: Double = 0
        var isHeadphonelessMonitoringEnabled: Bool = false
        var status: Status = .clear

        var maxHistoryBins: Int {
            config.windowBins + config.maxLagBins + 1
        }
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(configuration: Configuration = Configuration()) {
        self.state = OSAllocatedUnfairLock(initialState: State(config: configuration))
    }

    public var currentStatus: Status {
        state.withLock { $0.status }
    }

    public func setHeadphonelessMonitoringEnabled(_ enabled: Bool) {
        state.withLock { st in
            st.isHeadphonelessMonitoringEnabled = enabled
            if enabled {
                st.status = Status(
                    isFeedbackDetected: true,
                    peakCorrelation: max(st.status.peakCorrelation, 1.0),
                    estimatedLagMilliseconds: st.status.estimatedLagMilliseconds
                )
            } else if st.sustainedAboveThresholdSeconds < st.config.sustainedDurationSeconds {
                st.status = Status(
                    isFeedbackDetected: false,
                    peakCorrelation: st.status.peakCorrelation,
                    estimatedLagMilliseconds: st.status.estimatedLagMilliseconds
                )
            }
        }
    }

    /// Feeds one envelope bin (e.g., 10 ms RMS values for system audio and summed unmuted microphones).
    /// Returns the updated feedback status.
    @discardableResult
    public func pushEnvelopeBin(systemRMS: Float, micRMS: Float, systemAudioActive: Bool) -> Status {
        state.withLock { st in
            if st.isHeadphonelessMonitoringEnabled {
                st.status = Status(isFeedbackDetected: true, peakCorrelation: 1.0, estimatedLagMilliseconds: 0)
                return st.status
            }

            guard systemAudioActive else {
                st.systemEnvelope.removeAll(keepingCapacity: true)
                st.micEnvelope.removeAll(keepingCapacity: true)
                st.sustainedAboveThresholdSeconds = 0
                st.status = .clear
                return st.status
            }

            st.systemEnvelope.append(systemRMS)
            st.micEnvelope.append(micRMS)
            if st.systemEnvelope.count > st.maxHistoryBins {
                st.systemEnvelope.removeFirst()
                st.micEnvelope.removeFirst()
            }

            let requiredBins = st.config.windowBins + st.config.maxLagBins
            guard st.systemEnvelope.count >= requiredBins else {
                st.status = .clear
                return st.status
            }

            let count = st.systemEnvelope.count
            let win = st.config.windowBins
            let micStart = count - win

            // Verify both signals have meaningful energy above the noise gate.
            var micSum: Float = 0
            var micEnergy: Float = 0
            for i in 0..<win {
                let m = st.micEnvelope[micStart + i]
                micSum += m
                micEnergy += m * m
            }
            let micMean = micSum / Float(win)
            let micRMSOverall = sqrtf(micEnergy / Float(win))
            guard micRMSOverall >= st.config.noiseGateRMS else {
                st.sustainedAboveThresholdSeconds = max(0, st.sustainedAboveThresholdSeconds - st.config.binDurationSeconds * 2)
                st.status = Status(
                    isFeedbackDetected: st.sustainedAboveThresholdSeconds >= st.config.sustainedDurationSeconds,
                    peakCorrelation: 0,
                    estimatedLagMilliseconds: 0
                )
                return st.status
            }

            var bestCorr: Float = 0
            var bestLag: Int = st.config.minLagBins

            for lag in st.config.minLagBins...st.config.maxLagBins {
                let sysStart = count - win - lag
                var sysSum: Float = 0
                var sysEnergy: Float = 0
                for i in 0..<win {
                    let s = st.systemEnvelope[sysStart + i]
                    sysSum += s
                    sysEnergy += s * s
                }
                let sysRMSOverall = sqrtf(sysEnergy / Float(win))
                if sysRMSOverall < st.config.noiseGateRMS {
                    continue
                }

                let sysMean = sysSum / Float(win)
                var num: Float = 0
                var denSys: Float = 0
                var denMic: Float = 0

                for i in 0..<win {
                    let ds = st.systemEnvelope[sysStart + i] - sysMean
                    let dm = st.micEnvelope[micStart + i] - micMean
                    num += ds * dm
                    denSys += ds * ds
                    denMic += dm * dm
                }

                let denom = sqrtf(denSys * denMic)
                if denom > 1e-9 {
                    let corr = num / denom
                    if corr > bestCorr {
                        bestCorr = corr
                        bestLag = lag
                    }
                }
            }

            if bestCorr > st.config.correlationThreshold {
                st.sustainedAboveThresholdSeconds += st.config.binDurationSeconds
            } else {
                // Decay smoothly so brief pauses don't flicker, while clear non-feedback clears quickly.
                st.sustainedAboveThresholdSeconds = max(0, st.sustainedAboveThresholdSeconds - st.config.binDurationSeconds * 2)
            }

            let detected = st.sustainedAboveThresholdSeconds >= st.config.sustainedDurationSeconds
            st.status = Status(
                isFeedbackDetected: detected,
                peakCorrelation: bestCorr,
                estimatedLagMilliseconds: Double(bestLag) * st.config.binDurationSeconds * 1000.0
            )
            return st.status
        }
    }

    public func reset() {
        state.withLock { st in
            st.systemEnvelope.removeAll(keepingCapacity: true)
            st.micEnvelope.removeAll(keepingCapacity: true)
            st.sustainedAboveThresholdSeconds = 0
            st.status = st.isHeadphonelessMonitoringEnabled
                ? Status(isFeedbackDetected: true, peakCorrelation: 1.0, estimatedLagMilliseconds: 0)
                : .clear
        }
    }
}
