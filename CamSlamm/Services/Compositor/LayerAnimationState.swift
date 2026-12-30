import CoreGraphics
import Foundation
import os

// MARK: - Transition Easing Math

public extension TransitionEasing {
    /// Maps normalized progress `t` in `0.0 ... 1.0` to eased progress in `0.0 ... 1.0`.
    func evaluate(_ t: Double) -> Double {
        let x = max(0.0, min(1.0, t))
        switch self {
        case .linear:
            return x
        case .easeIn:
            return x * x * x
        case .easeOut:
            let inv = 1.0 - x
            return 1.0 - (inv * inv * inv)
        case .easeInOut:
            if x < 0.5 {
                return 4.0 * x * x * x
            } else {
                let f = -2.0 * x + 2.0
                return 1.0 - (f * f * f) / 2.0
            }
        }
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

    /// Evaluates the current alpha multiplier and normalized slide offset at `now`,
    /// advancing completed transitions to `.visible` or `.hidden`.
    public mutating func evaluate(at now: TimeInterval) -> EvaluatedLayerTransform {
        switch phase {
        case .hidden:
            return .hidden

        case .visible:
            return .fullyVisible

        case .entering(let startTime, let transition):
            let duration = transition.effectiveDuration
            guard duration > 0 else {
                phase = .visible
                return .fullyVisible
            }
            let rawProgress = max(0.0, min(1.0, (now - startTime) / duration))
            if rawProgress >= 1.0 {
                phase = .visible
                return .fullyVisible
            }
            let eased = transition.easing.evaluate(rawProgress)
            return Self.transform(for: transition, visibilityProgress: eased)

        case .exiting(let startTime, let transition):
            let duration = transition.effectiveDuration
            guard duration > 0 else {
                phase = .hidden
                return .hidden
            }
            let rawProgress = max(0.0, min(1.0, (now - startTime) / duration))
            if rawProgress >= 1.0 {
                phase = .hidden
                return .hidden
            }
            let easedExit = transition.easing.evaluate(rawProgress)
            let visibilityProgress = 1.0 - easedExit
            return Self.transform(for: transition, visibilityProgress: visibilityProgress)
        }
    }

    private static func transform(
        for transition: LayerTransition,
        visibilityProgress: Double
    ) -> EvaluatedLayerTransform {
        let v = CGFloat(max(0.0, min(1.0, visibilityProgress)))
        let offsetAmount = 1.0 - v

        switch transition {
        case .none:
            return v > 0 ? .fullyVisible : .hidden

        case .fade:
            return EvaluatedLayerTransform(
                alphaMultiplier: v,
                normalizedTranslation: .zero,
                shouldRender: v > 0.001
            )

        case .slide(let edge, _, _):
            return EvaluatedLayerTransform(
                alphaMultiplier: 1.0,
                normalizedTranslation: slideVector(edge: edge, amount: offsetAmount),
                shouldRender: true
            )

        case .slideAndFade(let edge, _, _):
            return EvaluatedLayerTransform(
                alphaMultiplier: v,
                normalizedTranslation: slideVector(edge: edge, amount: offsetAmount),
                shouldRender: v > 0.001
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
    private let states = OSAllocatedUnfairLock<[UUID: LayerAnimationState]>(initialState: [:])

    public init() {}

    /// Synchronizes visibility of `layer` and returns its evaluated animation transform at `now`.
    public func evaluate(layer: VideoLayer, at now: TimeInterval) -> EvaluatedLayerTransform {
        states.withLock { map in
            if var state = map[layer.id] {
                state.setVisible(
                    layer.isVisible,
                    at: now,
                    enterTransition: layer.enterTransition,
                    exitTransition: layer.exitTransition
                )
                let evaluated = state.evaluate(at: now)
                map[layer.id] = state
                return evaluated
            } else {
                let initial = LayerAnimationState(initiallyVisible: layer.isVisible)
                map[layer.id] = initial
                return layer.isVisible ? .fullyVisible : .hidden
            }
        }
    }

    /// Removes animation state for layers that are no longer part of the active profile.
    public func prune(keeping layerIDs: Set<UUID>) {
        states.withLock { map in
            map = map.filter { layerIDs.contains($0.key) }
        }
    }

    public func reset() {
        states.withLock { $0.removeAll() }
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
