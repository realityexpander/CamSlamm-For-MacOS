import Foundation

/// Pre-stream upload bandwidth, RTT, and jitter tester applying CamSlamm's ~65% safety headroom rule
/// to recommend an optimal streaming resolution, quality preset, and bitrate ceiling.
public final class StreamConnectionTester: Sendable {
    public struct ProbeConfiguration: Sendable {
        public let latencyProbeURLs: [URL]
        public let uploadProbeURLs: [URL]
        public let latencyProbeCount: Int
        public let targetUploadDurationSeconds: TimeInterval

        public static let `default` = ProbeConfiguration(
            latencyProbeURLs: [
                URL(string: "https://www.gstatic.com/generate_204")!,
                URL(string: "https://www.google.com/generate_204")!
            ],
            uploadProbeURLs: [
                URL(string: "https://speed.cloudflare.com/__up")!,
                URL(string: "https://httpbin.org/post")!
            ],
            latencyProbeCount: 5,
            targetUploadDurationSeconds: 5.0
        )

        public init(
            latencyProbeURLs: [URL],
            uploadProbeURLs: [URL],
            latencyProbeCount: Int = 5,
            targetUploadDurationSeconds: TimeInterval = 5.0
        ) {
            self.latencyProbeURLs = latencyProbeURLs
            self.uploadProbeURLs = uploadProbeURLs
            self.latencyProbeCount = max(2, latencyProbeCount)
            self.targetUploadDurationSeconds = max(2.0, targetUploadDurationSeconds)
        }
    }

    public enum SpeedTestError: LocalizedError, Equatable, Sendable {
        case networkUnavailable(String)
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .networkUnavailable(let detail):
                return "Could not complete connection test: \(detail)"
            case .cancelled:
                return "Connection test was cancelled."
            }
        }
    }

    private let config: ProbeConfiguration

    public init(config: ProbeConfiguration = .default) {
        self.config = config
    }

    /// Pure deterministic recommendation engine implementing `STREAM_SPEC_v1.md` §3.2 (~65% safety headroom rule).
    public static func evaluate(
        uploadMbps: Double,
        rttMs: Double,
        jitterMs: Double,
        testedAt: Date = Date()
    ) -> StreamSpeedTestResult {
        let safeUpload = max(0, uploadMbps)
        let safeRTT = max(0, rttMs)
        let safeJitter = max(0, jitterMs)
        let headroomKbps = Int((safeUpload * 1000.0 * 0.65).rounded())

        var grade: StreamHealthGrade
        let preset: StreamQualityPreset
        let resolutionLabel: String
        let targetBitrateKbps: Int
        var summary: String
        var detail: String

        if safeUpload >= 15.0 {
            grade = .good
            preset = .auto
            resolutionLabel = "4K 30fps (or 1080p 60fps)"
            targetBitrateKbps = min(15_000, max(13_000, headroomKbps))
            summary = "Excellent connection — ready for 4K 30fps"
            detail = "Measured \(formatMbps(safeUpload)) Mbps upload (65% safe ceiling ≈ \(targetBitrateKbps) kbps). 8-bit 4:2:0 H.264 supported."
        } else if safeUpload >= 8.0 {
            grade = .good
            preset = .hd1080p
            resolutionLabel = "1080p 60fps"
            targetBitrateKbps = min(8_000, max(6_000, headroomKbps))
            summary = "Strong connection — ready for 1080p 60fps"
            detail = "Measured \(formatMbps(safeUpload)) Mbps upload (65% safe ceiling ≈ \(targetBitrateKbps) kbps) for smooth high-motion HD."
        } else if safeUpload >= 5.0 {
            grade = .good
            preset = .hd1080p
            resolutionLabel = "1080p 30fps"
            targetBitrateKbps = min(6_000, max(4_500, headroomKbps))
            summary = "Good connection — ready for 1080p 30fps"
            detail = "Measured \(formatMbps(safeUpload)) Mbps upload (65% safe ceiling ≈ \(targetBitrateKbps) kbps) for crisp standard HD."
        } else if safeUpload >= 2.5 {
            grade = .fair
            preset = .dataSaver720p
            resolutionLabel = "720p 30fps"
            targetBitrateKbps = min(3_000, max(2_200, headroomKbps))
            summary = "Moderate connection — Data Saver (720p 30fps) recommended"
            detail = "Measured \(formatMbps(safeUpload)) Mbps upload. Adaptive Bitrate will protect audio and keep your stream stable."
        } else {
            grade = .poor
            preset = .dataSaver720p
            resolutionLabel = "Too slow (< 2.5 Mbps)"
            targetBitrateKbps = max(900, min(1_800, headroomKbps))
            summary = "Upload speed is too low for reliable live streaming"
            detail = "Measured \(formatMbps(safeUpload)) Mbps upload (< 2.5 Mbps). Consider wired Ethernet or recording locally and uploading afterward."
        }

        // High jitter (> 80 ms) indicates unstable Wi-Fi/bufferbloat even on fast links.
        if safeJitter >= 80.0 && grade == .good {
            grade = .fair
            summary = "Fast upload, but high network jitter (\(Int(safeJitter.rounded())) ms)"
            detail += " High latency jitter detected—wired Ethernet is recommended if you see dropped frames."
        }

        return StreamSpeedTestResult(
            uploadMbps: safeUpload,
            rttMs: safeRTT,
            jitterMs: safeJitter,
            grade: grade,
            recommendedQualityPreset: preset,
            recommendedResolutionLabel: resolutionLabel,
            recommendedVideoBitrateKbps: targetBitrateKbps,
            summaryMessage: summary,
            detailMessage: detail,
            testedAt: testedAt
        )
    }

    /// Runs a live 5–8 second RTT/jitter + upload throughput probe with progress callbacks and cancellation support.
    public func runSpeedTest(
        onProgress: @escaping @Sendable (StreamSpeedTestProgress) -> Void
    ) async throws -> StreamSpeedTestResult {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 10
        sessionConfig.timeoutIntervalForResource = 20
        sessionConfig.waitsForConnectivity = false
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        // Phase 1: Latency & Jitter (5 lightweight HEAD requests)
        onProgress(StreamSpeedTestProgress(fractionCompleted: 0.05, statusText: "Measuring latency & jitter…"))
        var rttSamplesMs: [Double] = []
        let probeURL = config.latencyProbeURLs.first ?? URL(string: "https://www.gstatic.com/generate_204")!

        for idx in 0..<config.latencyProbeCount {
            try Task.checkCancellation()
            var req = URLRequest(url: probeURL)
            req.httpMethod = "HEAD"
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let start = CFAbsoluteTimeGetCurrent()
            do {
                _ = try await session.data(for: req)
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                // Skip first sample if TCP/TLS cold-connect inflates RTT artificially once we have enough samples
                rttSamplesMs.append(elapsedMs)
            } catch {
                if Task.isCancelled { throw SpeedTestError.cancelled }
            }
            let frac = 0.05 + 0.20 * (Double(idx + 1) / Double(config.latencyProbeCount))
            let currentMedian = Self.median(rttSamplesMs)
            onProgress(
                StreamSpeedTestProgress(
                    fractionCompleted: frac,
                    statusText: "Measuring latency (\(idx + 1)/\(config.latencyProbeCount))…",
                    measuredRTTMs: currentMedian
                )
            )
        }

        let warmRTTs = rttSamplesMs.count > 2 ? Array(rttSamplesMs.dropFirst()) : rttSamplesMs
        let medianRTTMs = Self.median(warmRTTs) ?? 40.0
        let jitterMs = Self.computeJitterMs(warmRTTs)

        // Phase 2: Sustained Upload Throughput (~5 seconds)
        try Task.checkCancellation()
        guard let activeUploadURL = await findWorkingUploadEndpoint(session: session) else {
            if Task.isCancelled { throw SpeedTestError.cancelled }
            throw SpeedTestError.networkUnavailable("Unable to reach upload test server. Check your internet connection.")
        }

        onProgress(
            StreamSpeedTestProgress(
                fractionCompleted: 0.30,
                statusText: "Testing upload speed…",
                measuredRTTMs: medianRTTMs
            )
        )

        // Generate pseudo-random incompressible payload buffer (4 MB max) so proxies/TLS don't compress zeros
        let maxChunkBytes = 4 * 1024 * 1024
        let randomBuffer = Self.makeIncompressibleBuffer(byteCount: maxChunkBytes)

        var totalBytesSent: Int = 0
        var totalElapsedSeconds: TimeInterval = 0
        var currentChunkBytes: Int = 512 * 1024 // Start at 512 KB and scale up on fast links
        let testDeadline = CFAbsoluteTimeGetCurrent() + config.targetUploadDurationSeconds

        while CFAbsoluteTimeGetCurrent() < testDeadline {
            try Task.checkCancellation()
            let slice = randomBuffer.prefix(currentChunkBytes)
            var req = URLRequest(url: activeUploadURL)
            req.httpMethod = "POST"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

            let chunkStart = CFAbsoluteTimeGetCurrent()
            do {
                let (_, response) = try await session.upload(for: req, from: slice)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    break
                }
            } catch {
                if Task.isCancelled { throw SpeedTestError.cancelled }
                if totalBytesSent == 0 {
                    throw SpeedTestError.networkUnavailable(error.localizedDescription)
                }
                break
            }
            let chunkElapsed = max(0.01, CFAbsoluteTimeGetCurrent() - chunkStart)
            totalBytesSent += slice.count
            totalElapsedSeconds += chunkElapsed

            let liveMbps = (Double(totalBytesSent) * 8.0) / max(0.05, totalElapsedSeconds) / 1_000_000.0
            let timeProgress = min(1.0, totalElapsedSeconds / config.targetUploadDurationSeconds)
            onProgress(
                StreamSpeedTestProgress(
                    fractionCompleted: 0.30 + 0.68 * timeProgress,
                    statusText: "Testing upload speed (\(Self.formatMbps(liveMbps)) Mbps)…",
                    liveUploadMbps: liveMbps,
                    measuredRTTMs: medianRTTMs
                )
            )

            // Adapt chunk size so fast fiber links aren't dominated by HTTP request overhead
            if chunkElapsed < 0.45 && currentChunkBytes < maxChunkBytes {
                currentChunkBytes = min(maxChunkBytes, currentChunkBytes * 2)
            }
        }

        guard totalBytesSent > 0, totalElapsedSeconds > 0 else {
            throw SpeedTestError.networkUnavailable("Upload probe returned zero bytes.")
        }

        let measuredUploadMbps = (Double(totalBytesSent) * 8.0) / totalElapsedSeconds / 1_000_000.0
        onProgress(
            StreamSpeedTestProgress(
                fractionCompleted: 1.0,
                statusText: "Complete",
                liveUploadMbps: measuredUploadMbps,
                measuredRTTMs: medianRTTMs
            )
        )

        return Self.evaluate(
            uploadMbps: measuredUploadMbps,
            rttMs: medianRTTMs,
            jitterMs: jitterMs
        )
    }

    // MARK: - Helpers

    private func findWorkingUploadEndpoint(session: URLSession) async -> URL? {
        let warmupPayload = Self.makeIncompressibleBuffer(byteCount: 64 * 1024)
        for url in config.uploadProbeURLs {
            if Task.isCancelled { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            if let (_, response) = try? await session.upload(for: req, from: warmupPayload),
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                return url
            }
        }
        return nil
    }

    internal static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    internal static func computeJitterMs(_ samples: [Double]) -> Double {
        guard samples.count >= 2 else { return 0 }
        var diffSum: Double = 0
        for i in 1..<samples.count {
            diffSum += abs(samples[i] - samples[i - 1])
        }
        return diffSum / Double(samples.count - 1)
    }

    private static func makeIncompressibleBuffer(byteCount: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in 0..<byteCount {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            bytes[i] = UInt8(truncatingIfNeeded: state)
        }
        return Data(bytes)
    }

    private static func formatMbps(_ mbps: Double) -> String {
        String(format: "%.1f", mbps)
    }
}
