import CoreGraphics
import Foundation
import os

// MARK: - Transition Easing Math

public extension CubicBezierCurve {
    /// Samples the parametric cubic-bezier point `(x(u), y(u))` for `u` in `0.0 ... 1.0`
    /// (used by the interactive Cubic-Bezier Curve Editor graph).
    func samplePoint(at u: Double) -> CGPoint {
        let clampedU = max(0.0, min(1.0, u))
        let cx = 3.0 * x1
        let bx = 3.0 * (x2 - x1) - cx
        let ax = 1.0 - cx - bx

        let cy = 3.0 * y1
        let by = 3.0 * (y2 - y1) - cy
        let ay = 1.0 - cy - by

        let x = ((ax * clampedU + bx) * clampedU + cx) * clampedU
        let y = ((ay * clampedU + by) * clampedU + cy) * clampedU
        return CGPoint(x: x, y: y)
    }

    /// Evaluates the CSS `cubic-bezier(x1, y1, x2, y2)` curve at normalized time `t` in `0.0 ... 1.0`
    /// using Newton-Raphson iteration with a guaranteed-convergence bisection fallback.
    /// Output `y` is intentionally NOT clamped to `0.0 ... 1.0` so Overshoot (Back) and custom
    /// curves with `y1`/`y2` outside `[0, 1]` can overshoot cleanly.
    func evaluate(_ t: Double) -> Double {
        if t <= 0.0 { return 0.0 }
        if t >= 1.0 { return 1.0 }
        if abs(x1 - y1) < 1e-12 && abs(x2 - y2) < 1e-12 {
            return t
        }

        let cx = 3.0 * x1
        let bx = 3.0 * (x2 - x1) - cx
        let ax = 1.0 - cx - bx

        let cy = 3.0 * y1
        let by = 3.0 * (y2 - y1) - cy
        let ay = 1.0 - cy - by

        @inline(__always) func sampleX(_ u: Double) -> Double {
            ((ax * u + bx) * u + cx) * u
        }
        @inline(__always) func sampleDerivativeX(_ u: Double) -> Double {
            (3.0 * ax * u + 2.0 * bx) * u + cx
        }
        @inline(__always) func sampleY(_ u: Double) -> Double {
            ((ay * u + by) * u + cy) * u
        }

        var u = t
        var converged = false
        for _ in 0..<8 {
            let err = sampleX(u) - t
            if abs(err) < 1e-7 {
                converged = true
                break
            }
            let d = sampleDerivativeX(u)
            if abs(d) < 1e-6 {
                break
            }
            let next = u - err / d
            if next < 0.0 || next > 1.0 {
                break
            }
            u = next
        }

        if !converged {
            var lo = 0.0
            var hi = 1.0
            u = t
            for _ in 0..<24 {
                let x = sampleX(u)
                let err = x - t
                if abs(err) < 1e-7 {
                    break
                }
                if x < t {
                    lo = u
                } else {
                    hi = u
                }
                u = 0.5 * (lo + hi)
            }
        }

        return sampleY(u)
    }
}

public extension TransitionEasing {
    /// Maps normalized progress `t` in `0.0 ... 1.0` to eased progress (may exceed `1.0` for `.overshoot`).
    func evaluate(_ t: Double) -> Double {
        controlPoints.evaluate(t)
    }
}

// MARK: - Transition Completion Events

/// Emitted when a layer finishes playing an In or Out transition.
public struct LayerTransitionCompletionEvent: Equatable, Sendable {
    public let layerID: UUID
    public let phase: LayerTransitionPhase

    public init(layerID: UUID, phase: LayerTransitionPhase) {
        self.layerID = layerID
        self.phase = phase
    }
}

// MARK: - Per-Layer Enter / Exit Animation State

/// Evaluated visual transform for a single layer at a given render timestamp.
public struct EvaluatedLayerTransform: Equatable, Sendable {
    /// Multiplier in `0.0 ... 1.0` applied on top of `VideoLayer.opacity`.
    public let alphaMultiplier: CGFloat
    /// Normalized canvas translation offset (`dx, dy` in canvas fraction, e.g. `-1.0` = full canvas width left).
    /// Uses top-left UI coordinate conventions (`+dx` right, `+dy` down); compositor converts to Core Image Y-up.
    public let normalizedTranslation: CGVector
    /// Whether the layer should be drawn on the current frame.
    public let shouldRender: Bool

    public static let fullyVisible = EvaluatedLayerTransform(
        alphaMultiplier: 1.0,
        normalizedTranslation: .zero,
        shouldRender: true
    )

    public static let hidden = EvaluatedLayerTransform(
        alphaMultiplier: 0.0,
        normalizedTranslation: .zero,
        shouldRender: false
    )
}

/// Lightweight runtime animation state tracked inside the 60fps Core Image + Metal render loop.
public struct LayerAnimationState: Sendable {
    public enum Phase: Sendable, Equatable {
        case hidden
        case entering(startTime: TimeInterval, transition: LayerTransition)
        case visible
        case exiting(startTime: TimeInterval, transition: LayerTransition)
    }

    public private(set) var phase: Phase

    public init(initiallyVisible: Bool) {
        self.phase = initiallyVisible ? .visible : .hidden
    }

    public var isAnimating: Bool {
        switch phase {
        case .entering, .exiting:
            return true
        case .hidden, .visible:
            return false
        }
    }

    /// Updates target visibility and triggers the configured enter or exit transition.
    public mutating func setVisible(
        _ visible: Bool,
        at now: TimeInterval,
        enterTransition: LayerTransition,
        exitTransition: LayerTransition
    ) {
        if visible {
            switch phase {
            case .visible, .entering:
                return
            case .hidden, .exiting:
                if enterTransition.effectiveDuration <= 0 {
                    phase = .visible
                } else {
                    phase = .entering(startTime: now, transition: enterTransition)
                }
            }
        } else {
            switch phase {
            case .hidden, .exiting:
                return
            case .visible, .entering:
                if exitTransition.effectiveDuration <= 0 {
                    phase = .hidden
                } else {
                    phase = .exiting(startTime: now, transition: exitTransition)
                }
            }
        }
    }

    /// Replays the layer's In transition from the beginning (used by Layer Actions `Show layer` when already visible).
    public mutating func replayEnter(at now: TimeInterval, enterTransition: LayerTransition) {
        guard enterTransition.effectiveDuration > 0 else {
            phase = .visible
            return
        }
        phase = .entering(startTime: now, transition: enterTransition)
    }

    /// Immediately settles any in-flight transition to its resting state without emitting a completion event.
    public mutating func cancel() {
        switch phase {
        case .entering:
            phase = .visible
        case .exiting:
            phase = .hidden
        case .visible, .hidden:
            break
        }
    }

    /// Evaluates the current alpha multiplier and normalized slide offset at `now`,
    /// advancing completed transitions to `.visible` or `.hidden`.
    public mutating func evaluate(at now: TimeInterval) -> EvaluatedLayerTransform {
        evaluateWithCompletion(at: now).transform
    }

    /// Evaluates the transform and reports which phase (`.in` or `.out`) completed on this tick, if any.
    public mutating func evaluateWithCompletion(
        at now: TimeInterval
    ) -> (transform: EvaluatedLayerTransform, completedPhase: LayerTransitionPhase?) {
        switch phase {
        case .hidden:
            return (.hidden, nil)

        case .visible:
            return (.fullyVisible, nil)

        case .entering(let startTime, let transition):
            let duration = transition.effectiveDuration
            guard duration > 0 else {
                phase = .visible
                return (.fullyVisible, .in)
            }
            let rawProgress = max(0.0, min(1.0, (now - startTime) / duration))
            if rawProgress >= 1.0 {
                phase = .visible
                return (.fullyVisible, .in)
            }
            let eased = transition.easing.evaluate(rawProgress)
            return (Self.transform(for: transition, visibilityProgress: eased), nil)

        case .exiting(let startTime, let transition):
            let duration = transition.effectiveDuration
            guard duration > 0 else {
                phase = .hidden
                return (.hidden, .out)
            }
            let rawProgress = max(0.0, min(1.0, (now - startTime) / duration))
            if rawProgress >= 1.0 {
                phase = .hidden
                return (.hidden, .out)
            }
            let easedExit = transition.easing.evaluate(rawProgress)
            let visibilityProgress = 1.0 - easedExit
            return (Self.transform(for: transition, visibilityProgress: visibilityProgress), nil)
        }
    }

    /// Evaluates a preview transform for UI playback (`rawProgress` in `0.0 ... 1.0`) using the same
    /// unclamped slide overshoot and clamped fade alpha math as the live compositor.
    public static func previewTransform(
        for transition: LayerTransition,
        phase: LayerTransitionPhase,
        rawProgress: Double
    ) -> EvaluatedLayerTransform {
        let clampedRaw = max(0.0, min(1.0, rawProgress))
        guard transition.isActive else {
            return .fullyVisible
        }
        let eased = transition.easing.evaluate(clampedRaw)
        let visibilityProgress = (phase == .in) ? eased : (1.0 - eased)
        return transform(for: transition, visibilityProgress: visibilityProgress)
    }

    private static func transform(
        for transition: LayerTransition,
        visibilityProgress: Double
    ) -> EvaluatedLayerTransform {
        // Clamp opacity to 0...1 for Fade, but leave slide offset unclamped so Overshoot can move past target.
        let clampedAlpha = CGFloat(max(0.0, min(1.0, visibilityProgress)))
        let offsetAmount = CGFloat(1.0 - visibilityProgress)

        switch transition {
        case .none:
            return clampedAlpha > 0 ? .fullyVisible : .hidden

        case .fade:
            return EvaluatedLayerTransform(
                alphaMultiplier: clampedAlpha,
                normalizedTranslation: .zero,
                shouldRender: clampedAlpha > 0.001
            )

        case .slide(let edge, _, _):
            return EvaluatedLayerTransform(
                alphaMultiplier: 1.0,
                normalizedTranslation: slideVector(edge: edge, amount: offsetAmount),
                shouldRender: true
            )

        case .slideAndFade(let edge, _, _):
            return EvaluatedLayerTransform(
                alphaMultiplier: clampedAlpha,
                normalizedTranslation: slideVector(edge: edge, amount: offsetAmount),
                shouldRender: clampedAlpha > 0.001
            )
        }
    }

    private static func slideVector(edge: SlideEdge, amount: CGFloat) -> CGVector {
        switch edge {
        case .left:
            return CGVector(dx: -amount, dy: 0)
        case .right:
            return CGVector(dx: amount, dy: 0)
        case .top:
            return CGVector(dx: 0, dy: -amount)
        case .bottom:
            return CGVector(dx: 0, dy: amount)
        }
    }
}

public extension LayerTransition {
    var effectiveDuration: TimeInterval {
        switch self {
        case .none:
            return 0
        case .fade(let duration, _):
            return max(0, duration)
        case .slide(_, let duration, _):
            return max(0, duration)
        case .slideAndFade(_, let duration, _):
            return max(0, duration)
        }
    }

    var easing: TransitionEasing {
        switch self {
        case .none:
            return .linear
        case .fade(_, let easing):
            return easing
        case .slide(_, _, let easing):
            return easing
        case .slideAndFade(_, _, let easing):
            return easing
        }
    }
}

/// Thread-safe tracker managing `LayerAnimationState` for all scene and global layers.
public final class LayerAnimationTracker: Sendable {
    private struct Storage: Sendable {
        var states: [UUID: LayerAnimationState] = [:]
        var onTransitionCompleted: (@Sendable (LayerTransitionCompletionEvent) -> Void)?
        var revision: UInt64 = 0
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    public init() {}

    /// Monotonically incremented whenever animation state is externally mutated (replay, cancel, prune, reset).
    public var revision: UInt64 {
        storage.withLock { $0.revision }
    }

    /// Returns `true` if any tracked layer is currently mid-enter or mid-exit transition.
    public var hasActiveAnimations: Bool {
        storage.withLock { store in
            store.states.values.contains(where: \.isAnimating)
        }
    }

    /// Registers a thread-safe callback fired whenever a layer completes an In or Out transition.
    public func setOnTransitionCompleted(_ handler: (@Sendable (LayerTransitionCompletionEvent) -> Void)?) {
        storage.withLock { $0.onTransitionCompleted = handler }
    }

    /// Synchronizes visibility of `layer` and returns its evaluated animation transform at `now`.
    public func evaluate(layer: VideoLayer, at now: TimeInterval) -> EvaluatedLayerTransform {
        let result: (transform: EvaluatedLayerTransform, completedEvent: LayerTransitionCompletionEvent?, callback: (@Sendable (LayerTransitionCompletionEvent) -> Void)?) = storage.withLock { store in
            if var state = store.states[layer.id] {
                state.setVisible(
                    layer.isVisible,
                    at: now,
                    enterTransition: layer.enterTransition,
                    exitTransition: layer.exitTransition
                )
                let eval = state.evaluateWithCompletion(at: now)
                store.states[layer.id] = state
                let event = eval.completedPhase.map { LayerTransitionCompletionEvent(layerID: layer.id, phase: $0) }
                return (eval.transform, event, store.onTransitionCompleted)
            } else {
                let initial = LayerAnimationState(initiallyVisible: layer.isVisible)
                store.states[layer.id] = initial
                return (layer.isVisible ? .fullyVisible : .hidden, nil, nil)
            }
        }

        if let event = result.completedEvent, let callback = result.callback {
            callback(event)
        }
        return result.transform
    }

    /// Replays a layer's In transition from the beginning.
    public func replayEnter(for layerID: UUID, at now: TimeInterval, enterTransition: LayerTransition) {
        storage.withLock { store in
            var state = store.states[layerID] ?? LayerAnimationState(initiallyVisible: true)
            state.replayEnter(at: now, enterTransition: enterTransition)
            store.states[layerID] = state
            store.revision &+= 1
        }
    }

    /// Cancels all in-flight layer transitions immediately without emitting completion events.
    public func cancelAll() {
        storage.withLock { store in
            for key in store.states.keys {
                store.states[key]?.cancel()
            }
            store.revision &+= 1
        }
    }

    /// Removes animation state for layers that are no longer part of the active profile.
    public func prune(keeping layerIDs: Set<UUID>) {
        storage.withLock { store in
            store.states = store.states.filter { layerIDs.contains($0.key) }
            store.revision &+= 1
        }
    }

    public func reset() {
        storage.withLock { store in
            store.states.removeAll()
            store.revision &+= 1
        }
    }
}

// MARK: - Scene Switch Transitions (Cut, Fade, Slide Left / Right / Up / Down)

public enum SceneSwitchTransition: Equatable, Sendable {
    case cut
    case crossDissolve(duration: TimeInterval)
}

/// Pure, coordinate-space-aware offset and opacity calculation for Scene In/Out transitions.
public struct SceneTransitionTransform: Equatable, Sendable {
    public let offsetX: CGFloat
    public let offsetY: CGFloat
    public let opacity: CGFloat

    public init(offsetX: CGFloat = 0, offsetY: CGFloat = 0, opacity: CGFloat = 1) {
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.opacity = opacity
    }

    /// Evaluates translation & opacity for a scene transitioning in or out.
    /// - Parameters:
    ///   - kind: Transition effect (`none`, `fade`, `slideLeft`, `slideRight`, `slideUp`, `slideDown`).
    ///   - phase: `.in` (incoming scene enters `progress 0 -> 1`) or `.out` (outgoing scene leaves `progress 0 -> 1`).
    ///   - progress: Eased progress in `0.0...1.0`.
    ///   - size: Canvas / preview dimensions.
    ///   - yAxisPointsUp: `true` for Core Image (`+Y` up), `false` for SwiftUI (`+Y` down).
    public static func evaluate(
        kind: SceneTransitionKind,
        phase: SceneTransitionPhase,
        progress: Double,
        size: CGSize,
        yAxisPointsUp: Bool
    ) -> SceneTransitionTransform {
        let p = CGFloat(max(0.0, min(1.0, progress)))
        let upSign: CGFloat = yAxisPointsUp ? 1.0 : -1.0

        switch (kind, phase) {
        case (.none, _):
            return SceneTransitionTransform(offsetX: 0, offsetY: 0, opacity: 1)

        case (.fade, .in), (.crossDissolve, .in):
            return SceneTransitionTransform(offsetX: 0, offsetY: 0, opacity: p)
        case (.fade, .out), (.crossDissolve, .out):
            return SceneTransitionTransform(offsetX: 0, offsetY: 0, opacity: 1.0 - p)

        // Slide Left: moves leftward (-X)
        case (.slideLeft, .in):
            return SceneTransitionTransform(offsetX: (1.0 - p) * size.width, offsetY: 0, opacity: 1)
        case (.slideLeft, .out):
            return SceneTransitionTransform(offsetX: -p * size.width, offsetY: 0, opacity: 1)

        // Slide Right: moves rightward (+X)
        case (.slideRight, .in):
            return SceneTransitionTransform(offsetX: -(1.0 - p) * size.width, offsetY: 0, opacity: 1)
        case (.slideRight, .out):
            return SceneTransitionTransform(offsetX: p * size.width, offsetY: 0, opacity: 1)

        // Slide Up: moves upward (+Y in Core Image, -Y in SwiftUI)
        case (.slideUp, .in):
            return SceneTransitionTransform(offsetX: 0, offsetY: -(1.0 - p) * size.height * upSign, opacity: 1)
        case (.slideUp, .out):
            return SceneTransitionTransform(offsetX: 0, offsetY: p * size.height * upSign, opacity: 1)

        // Slide Down: moves downward (-Y in Core Image, +Y in SwiftUI)
        case (.slideDown, .in):
            return SceneTransitionTransform(offsetX: 0, offsetY: (1.0 - p) * size.height * upSign, opacity: 1)
        case (.slideDown, .out):
            return SceneTransitionTransform(offsetX: 0, offsetY: -p * size.height * upSign, opacity: 1)
        }
    }
}

public struct SceneCrossDissolveState: Sendable {
    public let outgoingScene: Scene
    public let startTime: TimeInterval
    public let duration: TimeInterval
    public let outTransition: SceneTransitionConfig
    public let inTransition: SceneTransitionConfig

    /// Legacy cross-dissolve initializer (fades incoming scene over outgoing scene).
    public init(outgoingScene: Scene, startTime: TimeInterval, duration: TimeInterval) {
        self.outgoingScene = outgoingScene
        self.startTime = startTime
        self.duration = max(0, duration)
        self.outTransition = .none
        self.inTransition = SceneTransitionConfig(kind: .fade, exactDurationSeconds: max(0, duration))
    }

    /// Per-scene In / Out transition state.
    public init(
        outgoingScene: Scene,
        startTime: TimeInterval,
        outTransition: SceneTransitionConfig,
        inTransition: SceneTransitionConfig
    ) {
        self.outgoingScene = outgoingScene
        self.startTime = startTime
        self.outTransition = outTransition
        self.inTransition = inTransition
        let outDur = outTransition.isActive ? outTransition.durationSeconds : 0.0
        let inDur = inTransition.isActive ? inTransition.durationSeconds : 0.0
        self.duration = max(outDur, inDur)
    }

    /// Returns overall eased transition progress in `0.0 ... 1.0` (`1.0` means all transitions finished).
    public func progress(at now: TimeInterval) -> Double {
        guard duration > 0 else { return 1.0 }
        let raw = max(0.0, min(1.0, (now - startTime) / duration))
        return TransitionEasing.easeInOut.evaluate(raw)
    }

    /// Eased progress (`0.0 ... 1.0`) for the outgoing scene's Out transition (`0.0` when inactive).
    public func outProgress(at now: TimeInterval) -> Double {
        guard outTransition.isActive else { return 0.0 }
        let raw = max(0.0, min(1.0, (now - startTime) / outTransition.durationSeconds))
        return TransitionEasing.easeInOut.evaluate(raw)
    }

    /// Eased progress (`0.0 ... 1.0`) for the incoming scene's In transition (`1.0` when inactive).
    public func inProgress(at now: TimeInterval) -> Double {
        guard inTransition.isActive else { return 1.0 }
        let raw = max(0.0, min(1.0, (now - startTime) / inTransition.durationSeconds))
        return TransitionEasing.easeInOut.evaluate(raw)
    }
}
