import AVFoundation
import CoreMedia
import Foundation
import Observation
import UniformTypeIdentifiers

public enum SoundEffectPlaybackStatus: String, Sendable, Equatable {
    case stopped
    case playing
    case paused
}

public struct SoundEffectPlaybackSnapshot: Sendable, Equatable {
    public var status: SoundEffectPlaybackStatus
    public var currentPositionSeconds: TimeInterval

    public init(status: SoundEffectPlaybackStatus = .stopped, currentPositionSeconds: TimeInterval = 0) {
        self.status = status
        self.currentPositionSeconds = currentPositionSeconds
    }
}

/// Manages multi-sound effect playback with frame-accurate Start/Stop trimming, live 0–100% volume & mute,
/// and real-time stereo PCM ingestion into `AudioMixerEngine` so sound effects are captured in recordings.
@Observable
@MainActor
public final class SoundEffectsEngine {
    public private(set) var playbackStates: [UUID: SoundEffectPlaybackSnapshot] = [:]
    public private(set) var mostRecentSoundEffectID: UUID?
    public private(set) var lastErrorMessage: String?

    @ObservationIgnored public let mixer: AudioMixerEngine
    @ObservationIgnored private let enableHardwareOutput: Bool
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var submixerNode: AVAudioMixerNode?
    @ObservationIgnored private var isTapInstalled: Bool = false
    @ObservationIgnored private var directSpeakerOutputEnabled: Bool = true
    @ObservationIgnored private var progressTimer: Timer?

    private final class PlayerSlot {
        let itemID: UUID
        var url: URL
        var didStartAccessing: Bool
        var bookmarkHash: Int
        var audioFile: AVAudioFile
        let playerNode: AVAudioPlayerNode
        var generation: UInt64 = 0
        var scheduledStartSeconds: TimeInterval = 0
        var scheduledEndSeconds: TimeInterval = 0
        var pausedPositionSeconds: TimeInterval?

        init(
            itemID: UUID,
            url: URL,
            didStartAccessing: Bool,
            bookmarkHash: Int,
            audioFile: AVAudioFile,
            playerNode: AVAudioPlayerNode
        ) {
            self.itemID = itemID
            self.url = url
            self.didStartAccessing = didStartAccessing
            self.bookmarkHash = bookmarkHash
            self.audioFile = audioFile
            self.playerNode = playerNode
        }

        func cleanupSecurityScope() {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
                didStartAccessing = false
            }
        }
    }

    @ObservationIgnored private var slots: [UUID: PlayerSlot] = [:]

    public init(mixer: AudioMixerEngine, enableHardwareOutput: Bool = true) {
        self.mixer = mixer
        self.enableHardwareOutput = enableHardwareOutput
        mixer.registerSource(.soundEffects, gain: 1.0, isMuted: false)
    }

    // MARK: - Audio File Classification & Duration Inspection

    public nonisolated static let supportedAudioExtensions: Set<String> = [
        "mp3", "wav", "aiff", "aif", "aifc", "m4a", "aac", "flac", "caf", "ogg", "oga", "opus"
    ]

    public nonisolated static func isSupportedAudioFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext), utType.conforms(to: .audio) {
            return true
        }
        return supportedAudioExtensions.contains(ext)
    }

    public nonisolated static func inspectAudioDuration(at url: URL) -> TimeInterval? {
        if let file = try? AVAudioFile(forReading: url) {
            let rate = file.processingFormat.sampleRate
            if rate > 0 && file.length > 0 {
                return Double(file.length) / rate
            }
        }
        return nil
    }

    // MARK: - Playback Controls

    public func snapshot(for item: SoundEffectItem) -> SoundEffectPlaybackSnapshot {
        playbackStates[item.id] ?? SoundEffectPlaybackSnapshot(
            status: .stopped,
            currentPositionSeconds: item.trimStartSeconds
        )
    }

    public func isPlaying(_ id: UUID) -> Bool {
        playbackStates[id]?.status == .playing
    }

    public func togglePlayPause(for item: SoundEffectItem) {
        let current = snapshot(for: item)
        switch current.status {
        case .playing:
            pause(item: item)
        case .paused:
            play(item: item, resumeFromPaused: true)
        case .stopped:
            play(item: item, resumeFromPaused: false)
        }
    }

    public func play(item: SoundEffectItem, resumeFromPaused: Bool = false) {
        mostRecentSoundEffectID = item.id
        guard enableHardwareOutput else {
            // In headless unit tests (`startHardware: false`), update logical state deterministically.
            let startPos: TimeInterval
            if resumeFromPaused, let existing = playbackStates[item.id], existing.status == .paused {
                startPos = max(item.trimStartSeconds, min(item.trimEndSeconds, existing.currentPositionSeconds))
            } else {
                startPos = item.trimStartSeconds
            }
            playbackStates[item.id] = SoundEffectPlaybackSnapshot(status: .playing, currentPositionSeconds: startPos)
            return
        }

        do {
            try ensureAudioGraphStarted()
            let slot = try resolveOrCreateSlot(for: item)

            let startSeconds: TimeInterval
            if resumeFromPaused,
               let pausedPos = slot.pausedPositionSeconds,
               pausedPos >= item.trimStartSeconds,
               pausedPos < item.trimEndSeconds - 0.02 {
                startSeconds = pausedPos
            } else {
                startSeconds = item.trimStartSeconds
            }
            let endSeconds = max(startSeconds + 0.01, min(item.durationSeconds, item.trimEndSeconds))

            let sampleRate = slot.audioFile.processingFormat.sampleRate
            let totalFrames = slot.audioFile.length
            let startFrame = max(0, min(totalFrames - 1, AVAudioFramePosition((startSeconds * sampleRate).rounded())))
            let endFrame = max(startFrame + 1, min(totalFrames, AVAudioFramePosition((endSeconds * sampleRate).rounded())))
            let frameCount = AVAudioFrameCount(max(1, endFrame - startFrame))

            slot.generation &+= 1
            let expectedGen = slot.generation
            slot.playerNode.stop()
            slot.playerNode.volume = item.isMuted ? 0.0 : max(0.0, min(1.0, item.volume))
            slot.scheduledStartSeconds = startSeconds
            slot.scheduledEndSeconds = endSeconds
            slot.pausedPositionSeconds = nil

            let completion = Self.makeSegmentCompletion(
                id: item.id,
                generation: expectedGen,
                engine: self
            )
            slot.playerNode.scheduleSegment(
                slot.audioFile,
                startingFrame: startFrame,
                frameCount: frameCount,
                at: nil,
                completionCallbackType: .dataPlayedBack,
                completionHandler: completion
            )
            slot.playerNode.play()

            playbackStates[item.id] = SoundEffectPlaybackSnapshot(
                status: .playing,
                currentPositionSeconds: startSeconds
            )
            lastErrorMessage = nil
            ensureProgressTimerRunning()
        } catch {
            lastErrorMessage = error.localizedDescription
            playbackStates[item.id] = SoundEffectPlaybackSnapshot(
                status: .stopped,
                currentPositionSeconds: item.trimStartSeconds
            )
        }
    }

    public func pause(item: SoundEffectItem) {
        guard enableHardwareOutput else {
            let pos = playbackStates[item.id]?.currentPositionSeconds ?? item.trimStartSeconds
            playbackStates[item.id] = SoundEffectPlaybackSnapshot(status: .paused, currentPositionSeconds: pos)
            return
        }

        guard let slot = slots[item.id] else {
            playbackStates[item.id] = SoundEffectPlaybackSnapshot(
                status: .stopped,
                currentPositionSeconds: item.trimStartSeconds
            )
            return
        }

        let livePosition = currentPlayheadSeconds(for: slot)
        let clampedPosition = max(item.trimStartSeconds, min(item.trimEndSeconds, livePosition))
        slot.generation &+= 1
        slot.playerNode.stop()
        slot.pausedPositionSeconds = clampedPosition
        playbackStates[item.id] = SoundEffectPlaybackSnapshot(
            status: .paused,
            currentPositionSeconds: clampedPosition
        )
        stopProgressTimerIfIdle()
    }

    public func stop(itemID: UUID, resetPosition: TimeInterval = 0) {
        if let slot = slots[itemID] {
            slot.generation &+= 1
            slot.playerNode.stop()
            slot.pausedPositionSeconds = nil
        }
        playbackStates[itemID] = SoundEffectPlaybackSnapshot(
            status: .stopped,
            currentPositionSeconds: resetPosition
        )
        stopProgressTimerIfIdle()
    }

    /// Stops the most recently played sound effect (if any is currently playing or paused).
    @discardableResult
    public func stopMostRecent(in items: [SoundEffectItem]) -> Bool {
        let targetID: UUID? = {
            if let recent = mostRecentSoundEffectID,
               let st = playbackStates[recent],
               st.status != .stopped {
                return recent
            }
            return playbackStates.first(where: { $0.value.status != .stopped })?.key
        }()
        guard let id = targetID else { return false }
        let resetPos = items.first(where: { $0.id == id })?.trimStartSeconds ?? 0
        stop(itemID: id, resetPosition: resetPos)
        return true
    }

    /// Pauses or resumes the most recently played sound effect.
    @discardableResult
    public func togglePauseMostRecent(in items: [SoundEffectItem]) -> Bool {
        let targetItem: SoundEffectItem? = {
            if let recent = mostRecentSoundEffectID,
               let matched = items.first(where: { $0.id == recent }) {
                return matched
            }
            if let activeID = playbackStates.first(where: { $0.value.status != .stopped })?.key,
               let matched = items.first(where: { $0.id == activeID }) {
                return matched
            }
            return nil
        }()
        guard let item = targetItem else { return false }
        togglePlayPause(for: item)
        return true
    }

    public func removeSound(itemID: UUID) {
        if mostRecentSoundEffectID == itemID {
            mostRecentSoundEffectID = nil
        }
        if let slot = slots.removeValue(forKey: itemID) {
            slot.generation &+= 1
            slot.playerNode.stop()
            if let engine = audioEngine {
                engine.detach(slot.playerNode)
            }
            slot.cleanupSecurityScope()
        }
        playbackStates.removeValue(forKey: itemID)
        stopProgressTimerIfIdle()
    }

    public func stopAll() {
        progressTimer?.invalidate()
        progressTimer = nil
        for (id, slot) in slots {
            slot.generation &+= 1
            slot.playerNode.stop()
            slot.pausedPositionSeconds = nil
            playbackStates[id] = SoundEffectPlaybackSnapshot(
                status: .stopped,
                currentPositionSeconds: slot.scheduledStartSeconds
            )
        }
        if isTapInstalled, let submixerNode {
            submixerNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        audioEngine?.stop()
    }

    /// Updates volume, mute, and trim bounds live when edited in the Sound Effects panel or Options dialog.
    public func syncItemSettings(_ item: SoundEffectItem) {
        let effectiveVolume: Float = item.isMuted ? 0.0 : max(0.0, min(1.0, item.volume))
        if let slot = slots[item.id] {
            slot.playerNode.volume = effectiveVolume

            if let paused = slot.pausedPositionSeconds {
                let clamped = max(item.trimStartSeconds, min(item.trimEndSeconds, paused))
                slot.pausedPositionSeconds = clamped
            }
        }

        if var snap = playbackStates[item.id] {
            if snap.status == .playing,
               enableHardwareOutput,
               let slot = slots[item.id],
               (abs(slot.scheduledEndSeconds - item.trimEndSeconds) > 0.01 ||
                currentPlayheadSeconds(for: slot) < item.trimStartSeconds) {
                let pos = currentPlayheadSeconds(for: slot)
                if pos >= item.trimEndSeconds {
                    stop(itemID: item.id, resetPosition: item.trimStartSeconds)
                    return
                }
            }
            snap.currentPositionSeconds = max(
                item.trimStartSeconds,
                min(item.trimEndSeconds, snap.currentPositionSeconds)
            )
            playbackStates[item.id] = snap
        }
    }

    /// Mutes direct speaker output when `AudioMixerEngine` headphone monitoring is active
    /// so sound effects aren't played twice through the headphones.
    public func setDirectSpeakerOutputEnabled(_ enabled: Bool) {
        directSpeakerOutputEnabled = enabled
        audioEngine?.mainMixerNode.outputVolume = enabled ? 1.0 : 0.0
    }

    // MARK: - Private Audio Graph & Helpers

    private func ensureAudioGraphStarted() throws {
        if let existing = audioEngine {
            if !existing.isRunning {
                try existing.start()
            }
            existing.mainMixerNode.outputVolume = directSpeakerOutputEnabled ? 1.0 : 0.0
            return
        }

        let engine = AVAudioEngine()
        let submixer = AVAudioMixerNode()
        engine.attach(submixer)
        engine.connect(submixer, to: engine.mainMixerNode, format: nil)
        engine.mainMixerNode.outputVolume = directSpeakerOutputEnabled ? 1.0 : 0.0

        let tapFormat = submixer.outputFormat(forBus: 0)
        if tapFormat.sampleRate > 0 && tapFormat.channelCount > 0 {
            submixer.installTap(
                onBus: 0,
                bufferSize: 1024,
                format: tapFormat,
                block: Self.makeTapBlock(mixer: mixer)
            )
            isTapInstalled = true
        }

        try engine.start()
        self.audioEngine = engine
        self.submixerNode = submixer
    }

    private func resolveOrCreateSlot(for item: SoundEffectItem) throws -> PlayerSlot {
        let hash = item.bookmark.hashValue
        if let existing = slots[item.id], existing.bookmarkHash == hash {
            return existing
        }

        // Clean up any outdated slot if bookmark changed
        if let old = slots.removeValue(forKey: item.id) {
            old.generation &+= 1
            old.playerNode.stop()
            audioEngine?.detach(old.playerNode)
            old.cleanupSecurityScope()
        }

        var isStale = false
        let url = try URL(
            resolvingBookmarkData: item.bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        let started = url.startAccessingSecurityScopedResource()
        do {
            let audioFile = try AVAudioFile(forReading: url)
            guard let engine = audioEngine, let submixer = submixerNode else {
                throw NSError(
                    domain: "com.camslamm.soundeffects",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Sound effects audio engine is not initialized."]
                )
            }

            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: submixer, format: audioFile.processingFormat)

            let slot = PlayerSlot(
                itemID: item.id,
                url: url,
                didStartAccessing: started,
                bookmarkHash: hash,
                audioFile: audioFile,
                playerNode: player
            )
            slots[item.id] = slot
            return slot
        } catch {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
            throw error
        }
    }

    private func currentPlayheadSeconds(for slot: PlayerSlot) -> TimeInterval {
        guard let nodeTime = slot.playerNode.lastRenderTime,
              let playerTime = slot.playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else {
            return slot.scheduledStartSeconds
        }
        let elapsed = max(0.0, Double(playerTime.sampleTime) / playerTime.sampleRate)
        return min(slot.scheduledEndSeconds, slot.scheduledStartSeconds + elapsed)
    }

    private func handleSegmentFinished(id: UUID, generation: UInt64) {
        guard let slot = slots[id], slot.generation == generation else { return }
        slot.pausedPositionSeconds = nil
        playbackStates[id] = SoundEffectPlaybackSnapshot(
            status: .stopped,
            currentPositionSeconds: slot.scheduledStartSeconds
        )
        stopProgressTimerIfIdle()
    }

    private func ensureProgressTimerRunning() {
        guard progressTimer == nil else { return }
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPlayingPositions()
            }
        }
    }

    private func refreshPlayingPositions() {
        var hasPlaying = false
        for (id, snap) in playbackStates where snap.status == .playing {
            guard let slot = slots[id] else { continue }
            hasPlaying = true
            let pos = currentPlayheadSeconds(for: slot)
            playbackStates[id] = SoundEffectPlaybackSnapshot(
                status: .playing,
                currentPositionSeconds: pos
            )
        }
        if !hasPlaying {
            stopProgressTimerIfIdle()
        }
    }

    private func stopProgressTimerIfIdle() {
        let anyPlaying = playbackStates.values.contains { $0.status == .playing }
        if !anyPlaying {
            progressTimer?.invalidate()
            progressTimer = nil
        }
    }

    // MARK: - Nonisolated Real-Time Audio Tap & Segment Callbacks

    nonisolated private static func makeSegmentCompletion(
        id: UUID,
        generation: UInt64,
        engine: SoundEffectsEngine
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        return { [weak engine] _ in
            Task { @MainActor [weak engine] in
                engine?.handleSegmentFinished(id: id, generation: generation)
            }
        }
    }

    nonisolated private static func makeTapBlock(
        mixer: AudioMixerEngine
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { buffer, _ in
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            let format = buffer.format
            let channels = Int(format.channelCount)
            guard channels > 0 else { return }

            var stereo = [Float](repeating: 0, count: frameLength * 2)
            var peak: Float = 0

            if format.isInterleaved {
                let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                guard let mData = abl.first?.mData else { return }
                let ptr = mData.assumingMemoryBound(to: Float.self)
                for i in 0..<frameLength {
                    let l = ptr[i * channels]
                    let r = channels > 1 ? ptr[i * channels + 1] : l
                    let mag = max(abs(l), abs(r))
                    if mag > peak { peak = mag }
                    stereo[i * 2] = l
                    stereo[i * 2 + 1] = r
                }
            } else {
                guard let chData = buffer.floatChannelData else { return }
                let lPtr = chData[0]
                let rPtr = channels > 1 ? chData[1] : chData[0]
                for i in 0..<frameLength {
                    let l = lPtr[i]
                    let r = rPtr[i]
                    let mag = max(abs(l), abs(r))
                    if mag > peak { peak = mag }
                    stereo[i * 2] = l
                    stereo[i * 2 + 1] = r
                }
            }

            // Skip silent buffers when no sound effects are actively emitting energy
            guard peak > 1e-6 else { return }

            let canonical: [Float]
            if abs(format.sampleRate - AudioCanonicalFormat.sampleRate) < 1.0 {
                canonical = stereo
            } else {
                canonical = resampleStereoLinear(
                    stereo,
                    fromRate: format.sampleRate,
                    toRate: AudioCanonicalFormat.sampleRate
                )
            }

            let hostTime = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
            mixer.ingestInterleavedStereo(canonical, source: .soundEffects, hostTimeSeconds: hostTime)
        }
    }

    nonisolated private static func resampleStereoLinear(
        _ input: [Float],
        fromRate: Double,
        toRate: Double
    ) -> [Float] {
        let inFrames = input.count / 2
        guard inFrames > 1, fromRate > 0, toRate > 0 else { return input }
        let ratio = fromRate / toRate
        let outFrames = max(1, Int(round(Double(inFrames) / ratio)))
        var out = [Float](repeating: 0, count: outFrames * 2)

        for i in 0..<outFrames {
            let pos = Double(i) * ratio
            let idx0 = min(Int(pos), inFrames - 1)
            let idx1 = min(idx0 + 1, inFrames - 1)
            let frac = Float(pos - Double(idx0))

            out[i * 2] = input[idx0 * 2] + (input[idx1 * 2] - input[idx0 * 2]) * frac
            out[i * 2 + 1] = input[idx0 * 2 + 1] + (input[idx1 * 2 + 1] - input[idx0 * 2 + 1]) * frac
        }
        return out
    }
}
