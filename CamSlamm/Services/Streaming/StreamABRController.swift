import Foundation

/// Deterministic Adaptive Bitrate (ABR) controller for live streaming.
///
/// Sampled every ~2 seconds with current network send-buffer backlog, RTT, and dropped video frame delta:
/// - **Degrades smoothly** by stepping down video bitrate (and FPS under severe congestion) without disconnecting
///   and **never starving audio bitrate**.
/// - **Auto-recovers** after `recoveryHoldSeconds` (default 16 s) of healthy network conditions, restoring FPS first
///   and then stepping video bitrate back up gradually toward the ceiling.
public struct StreamABRController: Sendable, Equatable {
    public struct Sample: Sendable, Equatable {
        public let sendBufferBytes: Int
        public let rttMs: Double
        public let droppedFramesDelta: Int
        public let elapsedIntervalSeconds: TimeInterval

        public init(
            sendBufferBytes: Int,
            rttMs: Double,
            droppedFramesDelta: Int,
            elapsedIntervalSeconds: TimeInterval = 2.0
        ) {
            self.sendBufferBytes = max(0, sendBufferBytes)
            self.rttMs = max(0, rttMs)
            self.droppedFramesDelta = max(0, droppedFramesDelta)
            self.elapsedIntervalSeconds = max(0.1, elapsedIntervalSeconds)
        }
    }

    public struct Decision: Sendable, Equatable {
        public let videoBitrateKbps: Int
        public let effectiveFPS: Int
        public let health: StreamHealthGrade
        public let didBitrateChange: Bool
        public let didFPSChange: Bool

        public init(
            videoBitrateKbps: Int,
            effectiveFPS: Int,
            health: StreamHealthGrade,
            didBitrateChange: Bool,
            didFPSChange: Bool
        ) {
            self.videoBitrateKbps = videoBitrateKbps
            self.effectiveFPS = effectiveFPS
            self.health = health
            self.didBitrateChange = didBitrateChange
            self.didFPSChange = didFPSChange
        }
    }

    public let ceilingBitrateKbps: Int
    public let floorBitrateKbps: Int
    public let targetFPS: Int
    public let minDegradedFPS: Int
    public let recoveryHoldSeconds: TimeInterval

    public private(set) var currentBitrateKbps: Int
    public private(set) var currentFPS: Int
    public private(set) var currentHealth: StreamHealthGrade = .good
    public private(set) var consecutiveHealthySeconds: TimeInterval = 0
    public private(set) var consecutiveCongestedSamples: Int = 0

    public init(
        ceilingBitrateKbps: Int,
        floorBitrateKbps: Int,
        targetFPS: Int,
        recoveryHoldSeconds: TimeInterval = 16.0
    ) {
        let safeCeiling = max(800, ceilingBitrateKbps)
        let safeFloor = max(500, min(safeCeiling, floorBitrateKbps))
        let safeTargetFPS = max(24, targetFPS)
        self.ceilingBitrateKbps = safeCeiling
        self.floorBitrateKbps = safeFloor
        self.targetFPS = safeTargetFPS
        self.minDegradedFPS = safeTargetFPS >= 60 ? 30 : 24
        self.recoveryHoldSeconds = max(4.0, recoveryHoldSeconds)
        self.currentBitrateKbps = safeCeiling
        self.currentFPS = safeTargetFPS
    }

    /// Evaluates one telemetry interval and returns the updated bitrate, FPS, and stream health grade.
    public mutating func evaluate(_ sample: Sample) -> Decision {
        let prevBitrate = currentBitrateKbps
        let prevFPS = currentFPS

        // Dynamic high-water threshold scales with current bitrate (~0.6 s of video buffer)
        let bytesPerSecond = max(125_000, (currentBitrateKbps * 1000) / 8)
        let highWaterBytes = max(160_000, Int(Double(bytesPerSecond) * 0.65))
        let severeWaterBytes = max(360_000, Int(Double(bytesPerSecond) * 1.4))
        let lowWaterBytes = max(48_000, Int(Double(bytesPerSecond) * 0.2))

        let isSevere = sample.sendBufferBytes >= severeWaterBytes
            || sample.droppedFramesDelta >= 6
            || sample.rttMs >= 900
        let isCongested = isSevere
            || sample.sendBufferBytes >= highWaterBytes
            || sample.droppedFramesDelta >= 2
            || sample.rttMs >= 450

        if isCongested {
            consecutiveHealthySeconds = 0
            consecutiveCongestedSamples += 1

            let reductionFactor: Double = isSevere ? 0.72 : 0.82
            let reduced = Int((Double(currentBitrateKbps) * reductionFactor).rounded())
            currentBitrateKbps = max(floorBitrateKbps, reduced)

            // Under severe or sustained congestion near the floor, step down FPS while preserving audio.
            if (isSevere || consecutiveCongestedSamples >= 3)
                && currentBitrateKbps <= Int(Double(floorBitrateKbps) * 1.25)
                && currentFPS > minDegradedFPS {
                currentFPS = minDegradedFPS
            }

            if isSevere || currentBitrateKbps <= Int(Double(floorBitrateKbps) * 1.15) || currentFPS < targetFPS {
                currentHealth = .poor
            } else {
                currentHealth = .fair
            }
        } else {
            consecutiveCongestedSamples = 0
            let isClean = sample.droppedFramesDelta == 0
                && sample.sendBufferBytes <= lowWaterBytes
                && sample.rttMs < 250

            if isClean {
                consecutiveHealthySeconds += sample.elapsedIntervalSeconds
                if consecutiveHealthySeconds >= recoveryHoldSeconds {
                    // Step up smoothly: restore FPS first if degraded, otherwise step bitrate up by +15%.
                    if currentFPS < targetFPS {
                        currentFPS = targetFPS
                        consecutiveHealthySeconds = recoveryHoldSeconds * 0.5
                    } else if currentBitrateKbps < ceilingBitrateKbps {
                        let stepped = Int((Double(currentBitrateKbps) * 1.15).rounded())
                        currentBitrateKbps = min(ceilingBitrateKbps, max(currentBitrateKbps + 200, stepped))
                        consecutiveHealthySeconds = recoveryHoldSeconds * 0.5
                    }
                }
            } else {
                // Mild traffic: hold steady without degrading or stepping up.
                consecutiveHealthySeconds = max(0, consecutiveHealthySeconds - sample.elapsedIntervalSeconds * 0.5)
            }

            let ratio = Double(currentBitrateKbps) / Double(max(1, ceilingBitrateKbps))
            if currentFPS < targetFPS || ratio < 0.55 {
                currentHealth = .poor
            } else if ratio < 0.85 || !isClean {
                currentHealth = .fair
            } else {
                currentHealth = .good
            }
        }

        return Decision(
            videoBitrateKbps: currentBitrateKbps,
            effectiveFPS: currentFPS,
            health: currentHealth,
            didBitrateChange: currentBitrateKbps != prevBitrate,
            didFPSChange: currentFPS != prevFPS
        )
    }

    public mutating func reset() {
        currentBitrateKbps = ceilingBitrateKbps
        currentFPS = targetFPS
        currentHealth = .good
        consecutiveHealthySeconds = 0
        consecutiveCongestedSamples = 0
    }
}
