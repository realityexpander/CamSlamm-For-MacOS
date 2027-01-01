import Foundation
import Observation

/// Manages active scene selection, last-used scene history (`⌘⌫`), scene cross-dissolve transitions,
/// and Ecamm-parity dual-state **Preview Mode (`⌘↵`) / Publish (`↵`)** staging.
@Observable
@MainActor
public final class ScenePresentationController {
    public private(set) var liveScene: Scene
    public private(set) var stagedScene: Scene?
    public private(set) var isPreviewMode: Bool = false
    public private(set) var lastUsedSceneID: UUID?
    public private(set) var activeCrossDissolve: SceneCrossDissolveState?

    public var defaultSwitchTransition: SceneSwitchTransition = .cut

    public init(initialScene: Scene) {
        self.liveScene = initialScene
    }

    /// The scene currently being edited in the workspace (staged copy in Preview Mode, otherwise live scene).
    public var editableScene: Scene {
        isPreviewMode ? (stagedScene ?? liveScene) : liveScene
    }

    /// Enters Preview Mode by snapshotting `liveScene` into `stagedScene` so edits stay off-recording.
    public func enterPreviewMode() {
        guard !isPreviewMode else { return }
        stagedScene = liveScene
        isPreviewMode = true
    }

    /// Leaves Preview Mode without publishing, discarding staged edits and leaving `liveScene` untouched.
    public func leavePreviewMode() {
        guard isPreviewMode else { return }
        stagedScene = nil
        isPreviewMode = false
    }

    public func togglePreviewMode() {
        if isPreviewMode {
            leavePreviewMode()
        } else {
            enterPreviewMode()
        }
    }

    /// Promotes `stagedScene` to `liveScene` (with per-scene In/Out transitions or optional explicit transition) and exits Preview Mode.
    /// Returns the newly published live scene so callers can persist it into the active `Profile`.
    @discardableResult
    public func publishPreview(
        at now: TimeInterval = Date().timeIntervalSinceReferenceDate,
        transition: SceneSwitchTransition? = nil
    ) -> Scene {
        guard isPreviewMode, let staged = stagedScene else {
            return liveScene
        }
        let previous = liveScene
        if previous.id != staged.id {
            lastUsedSceneID = previous.id
            applyTransition(from: previous, to: staged, at: now, explicitTransition: transition)
        } else {
            applyTransition(from: previous, to: staged, at: now, explicitTransition: transition ?? defaultSwitchTransition)
        }
        liveScene = staged
        stagedScene = nil
        isPreviewMode = false
        return liveScene
    }

    /// Switches directly to `targetScene` (live if Preview Mode is off, or into `stagedScene` if Preview Mode is on).
    public func selectScene(
        _ targetScene: Scene,
        at now: TimeInterval = Date().timeIntervalSinceReferenceDate,
        transition: SceneSwitchTransition? = nil
    ) {
        if isPreviewMode {
            stagedScene = targetScene
        } else {
            let previous = liveScene
            if previous.id != targetScene.id {
                lastUsedSceneID = previous.id
                applyTransition(from: previous, to: targetScene, at: now, explicitTransition: transition)
            }
            liveScene = targetScene
        }
    }

    /// Mutates the currently editable scene (`stagedScene` during Preview Mode, otherwise `liveScene`).
    /// Respects `Scene.isLocked` unless `ignoreLock == true`.
    @discardableResult
    public func updateEditableScene(ignoreLock: Bool = false, _ mutate: (inout Scene) -> Void) -> Bool {
        if isPreviewMode {
            var draft = stagedScene ?? liveScene
            if draft.isLocked && !ignoreLock { return false }
            mutate(&draft)
            stagedScene = draft
            return true
        } else {
            var current = liveScene
            if current.isLocked && !ignoreLock { return false }
            mutate(&current)
            liveScene = current
            return true
        }
    }

    /// Applies a mutation to both `liveScene` and `stagedScene` (when present) regardless of lock state.
    public func updateAllPresentationScenes(_ mutate: (inout Scene) -> Void) {
        var live = liveScene
        mutate(&live)
        liveScene = live
        if var staged = stagedScene {
            mutate(&staged)
            stagedScene = staged
        }
    }

    public func clearCompletedCrossDissolve(at now: TimeInterval) {
        guard let dissolve = activeCrossDissolve else { return }
        if dissolve.progress(at: now) >= 1.0 {
            activeCrossDissolve = nil
        }
    }

    public func cancelActiveCrossDissolve() {
        activeCrossDissolve = nil
    }

    // MARK: - Private

    private func applyTransition(
        from outgoing: Scene,
        to incoming: Scene,
        at now: TimeInterval,
        explicitTransition: SceneSwitchTransition?
    ) {
        if let explicit = explicitTransition {
            applySwitchTransition(from: outgoing, at: now, transition: explicit)
            return
        }

        let outT = outgoing.outTransition
        let inT = incoming.inTransition
        if outT.isActive || inT.isActive {
            activeCrossDissolve = SceneCrossDissolveState(
                outgoingScene: outgoing,
                startTime: now,
                outTransition: outT,
                inTransition: inT
            )
            return
        }

        applySwitchTransition(from: outgoing, at: now, transition: defaultSwitchTransition)
    }

    private func applySwitchTransition(from outgoing: Scene, at now: TimeInterval, transition: SceneSwitchTransition) {
        switch transition {
        case .cut:
            activeCrossDissolve = nil
        case .crossDissolve(let duration) where duration > 0:
            activeCrossDissolve = SceneCrossDissolveState(
                outgoingScene: outgoing,
                startTime: now,
                duration: duration
            )
        case .crossDissolve:
            activeCrossDissolve = nil
        }
    }
}
