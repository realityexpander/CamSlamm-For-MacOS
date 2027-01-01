import AVFoundation
import Foundation
import os
import Speech

public enum TranscriptionError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied
    case recognizerUnavailable
    case onDeviceRecognitionUnsupported
    case localeNotSupported(String)
    case audioExtractionFailed(String)
    case emptyTranscript
    case underlying(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Speech Recognition permission was denied. Enable it for CamSlamm in System Settings → Privacy & Security → Speech Recognition."
        case .recognizerUnavailable:
            return "On-device Speech Recognition is currently unavailable on this Mac."
        case .onDeviceRecognitionUnsupported:
            return "On-device Speech Recognition is not supported for the current language."
        case .localeNotSupported(let id):
            return "Speech Recognition is not supported for locale \(id)."
        case .audioExtractionFailed(let msg):
            return "Could not extract audio from recording: \(msg)"
        case .emptyTranscript:
            return "No spoken audio was detected in this recording."
        case .underlying(let msg):
            return "Transcription failed: \(msg)"
        }
    }
}

public protocol TranscriptionService: Sendable {
    func transcribe(mediaURL: URL, locale: Locale) async throws -> String
}

/// On-device Apple Speech transcription service supporting macOS 14.0+.
/// Uses `SpeechAnalyzer` + `SpeechTranscriber` + `AssetInventory` on macOS 26.0+
/// and `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true` on macOS 14–25.
public final class AppleSpeechTranscriptionService: TranscriptionService {
    public init() {}

    public func transcribe(mediaURL: URL, locale: Locale = .current) async throws -> String {
        let extracted = try await Self.prepareAudioFileURL(from: mediaURL)
        defer {
            if extracted.isTemporary {
                try? FileManager.default.removeItem(at: extracted.url)
            }
        }

        if #available(macOS 26.0, *) {
            if SpeechTranscriber.isAvailable {
                return try await transcribeWithSpeechAnalyzer(audioURL: extracted.url, locale: locale)
            }
        }

        return try await transcribeWithLegacyRecognizer(audioURL: extracted.url, locale: locale)
    }

    /// Formats a video offset in seconds as `[MM:SS]` (or `[HH:MM:SS]` when `>= 1 hour`).
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds.rounded(.down) : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "[%02d:%02d:%02d]", hours, minutes, secs)
        }
        return String(format: "[%02d:%02d]", minutes, secs)
    }

    /// Groups `(timestamp, text)` speech segments into readable timestamped lines (`[MM:SS] ...`)
    /// so both the Transcription viewer and the AI Metadata Draft prompt receive real video timestamps.
    public static func formatTimestampedSegments(
        _ segments: [(timestamp: TimeInterval, text: String)],
        maxLineIntervalSeconds: TimeInterval = 15.0
    ) -> String {
        var lines: [String] = []
        var currentStart: TimeInterval?
        var currentTokens: [String] = []

        func flush() {
            guard let start = currentStart, !currentTokens.isEmpty else { return }
            let joined = currentTokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                lines.append("\(formatTimestamp(start)) \(joined)")
            }
            currentStart = nil
            currentTokens.removeAll(keepingCapacity: true)
        }

        for seg in segments {
            let token = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            if let start = currentStart {
                let elapsed = seg.timestamp - start
                let prevEndsSentence = currentTokens.last.map {
                    $0.hasSuffix(".") || $0.hasSuffix("!") || $0.hasSuffix("?")
                } ?? false
                if elapsed >= maxLineIntervalSeconds || (prevEndsSentence && elapsed >= 8.0) {
                    flush()
                    currentStart = seg.timestamp
                }
            } else {
                currentStart = seg.timestamp
            }
            currentTokens.append(token)
        }
        flush()
        return lines.joined(separator: "\n")
    }

    // MARK: - macOS 26.0+ SpeechAnalyzer Path

    @available(macOS 26.0, *)
    private func transcribeWithSpeechAnalyzer(audioURL: URL, locale: Locale) async throws -> String {
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw TranscriptionError.localeNotSupported(locale.identifier)
        }

        let transcriber = SpeechTranscriber(locale: supportedLocale, preset: .transcription)
        if let installRequest = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await installRequest.downloadAndInstall()
        }

        let audioFile = try AVAudioFile(forReading: audioURL)
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let transcriptTask = Task<String, Error> {
            var timedSegments: [(timestamp: TimeInterval, text: String)] = []
            for try await result in transcriber.results {
                if result.isFinal {
                    let piece = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !piece.isEmpty {
                        let startSecs = result.range.start.seconds
                        let ts = startSecs.isFinite && startSecs >= 0 ? startSecs : 0
                        timedSegments.append((timestamp: ts, text: piece))
                    }
                }
            }
            return Self.formatTimestampedSegments(timedSegments)
        }

        do {
            try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
            let transcript = try await transcriptTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else {
                throw TranscriptionError.emptyTranscript
            }
            return transcript
        } catch {
            transcriptTask.cancel()
            throw error
        }
    }

    // MARK: - macOS 14.0–25.x SFSpeechRecognizer On-Device Path

    private func transcribeWithLegacyRecognizer(audioURL: URL, locale: Locale) async throws -> String {
        let authStatus = await Self.requestSpeechAuthorization()
        guard authStatus == .authorized else {
            throw TranscriptionError.permissionDenied
        }

        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw TranscriptionError.recognizerUnavailable
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw TranscriptionError.onDeviceRecognitionUnsupported
        }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false

        let transcript: String = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            _ = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: TranscriptionError.underlying(error.localizedDescription))
                    }
                    return
                }
                guard let result, result.isFinal else { return }
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    let segments = result.bestTranscription.segments.map {
                        (timestamp: $0.timestamp, text: $0.substring)
                    }
                    let formatted = Self.formatTimestampedSegments(segments)
                    let fallback = result.bestTranscription.formattedString
                    continuation.resume(returning: formatted.isEmpty ? fallback : formatted)
                }
            }
        }

        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TranscriptionError.emptyTranscript
        }
        return trimmed
    }

    private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    // MARK: - Audio Track Extraction for Video Containers (.mov / .mp4)

    public static func prepareAudioFileURL(from mediaURL: URL) async throws -> (url: URL, isTemporary: Bool) {
        let ext = mediaURL.pathExtension.lowercased()
        if ["wav", "m4a", "caf", "aif", "aiff", "mp3"].contains(ext) {
            return (mediaURL, false)
        }

        let asset = AVURLAsset(url: mediaURL)
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw TranscriptionError.audioExtractionFailed("Could not create AVAssetExportSession for audio extraction.")
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("camslamm_stt_\(UUID().uuidString).m4a", isDirectory: false)
        exportSession.outputURL = tempURL
        exportSession.outputFileType = .m4a

        let exportBox = SendableExportSession(session: exportSession)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exportBox.session.exportAsynchronously {
                continuation.resume()
            }
        }

        guard exportBox.session.status == .completed else {
            try? FileManager.default.removeItem(at: tempURL)
            let msg = exportBox.session.error?.localizedDescription ?? "Unknown export failure"
            throw TranscriptionError.audioExtractionFailed(msg)
        }

        return (tempURL, true)
    }
}

private struct SendableExportSession: @unchecked Sendable {
    let session: AVAssetExportSession
}
