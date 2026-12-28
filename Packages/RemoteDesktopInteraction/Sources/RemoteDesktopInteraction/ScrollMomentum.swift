// Copyright © 2026 Turing Software, LLC
// SPDX-License-Identifier: Apache-2.0
//
// Release weights from Flutter's MacOSScrollViewFlingVelocityTracker (BSD-3-Clause, © 2014 The Flutter Authors).
// Speed-dependent friction adapted from WebKit's MomentumEventDispatcher (BSD-2-Clause, © 2021 Apple Inc.).

import RemoteDesktopCore

extension GestureConfiguration {
    /// Remote pixels per view point, signed for the scroll direction.
    func scrollFactor(in context: InteractionContext) -> Double {
        (naturalScrolling ? 1 : -1) * scrollSpeed / context.viewport.scale
    }
}

/// Smoothed velocity in view points per second. Accumulate short steps until enough time has
/// passed to measure them together.
struct ScrollVelocity: Sendable, Hashable {
    /// Combine updates delivered less than 4 ms apart before dividing by elapsed time.
    static let minimumInterval = 0.004

    private(set) var value = ViewVector.zero
    private var pending = ViewVector.zero
    private var time: Double

    init(at time: Double) {
        self.time = time
    }

    mutating func accumulate(_ delta: ViewVector) {
        pending = pending + delta
    }

    mutating func moved(by delta: ViewVector, at time: Double) {
        accumulate(delta)
        let elapsed = time - self.time
        guard elapsed >= Self.minimumInterval else { return }
        let instant = pending * (1 / elapsed)
        value = value == .zero ? instant : value * 0.3 + instant * 0.7
        self.time = time
        pending = .zero
    }
}

/// A physical trackpad can report a high release speed even for a single small pan step.
/// Measure the last few steps in view points per second, before zoom or scroll speed applies.
struct TrackpadVelocity: Sendable, Hashable {
    /// Spread a short swipe over at least 80 ms. A 10-point swipe then just clears the
    /// 120 points/s threshold, even if the recogniser delivers it all at once.
    private static let minimumDuration = 0.08

    private var distance: Double
    private var lastStep: ViewVector
    private var fallback: ViewVector
    private var oldest: ViewVector?
    private var previous: ViewVector?
    private var latest: ViewVector?
    private var pending = ViewVector.zero
    private var sampleTime: Double
    private(set) var lastMove: Double

    init(first step: ViewVector, reported: ViewVector, at time: Double) {
        distance = step.length
        lastStep = step
        fallback = reported
        sampleTime = time
        lastMove = time
    }

    mutating func moved(by step: ViewVector, reported: ViewVector, at time: Double) {
        // Neither a pause nor a reversal should carry the previous flick into a correction.
        if time - lastMove > ScrollMomentum.maximumPause {
            self = Self(first: step, reported: reported, at: time)
            return
        }
        if lastStep.dx * step.dx + lastStep.dy * step.dy < 0 {
            self = Self(first: .zero, reported: .zero, at: lastMove)
        }
        if reported != .zero { fallback = reported }
        lastStep = step
        lastMove = time
        distance += step.length
        pending = pending + step
        let elapsed = time - sampleTime
        guard elapsed >= ScrollVelocity.minimumInterval else { return }
        oldest = previous
        previous = latest
        latest = pending * (1 / elapsed)
        pending = .zero
        sampleTime = time
    }

    func release(reported: ViewVector) -> ViewVector {
        var velocity = latest ?? reported
        // A single step gives no interval to measure. After a quick reversal the
        // recogniser's last speed can still point in the old direction.
        if latest == nil, reported == .zero, fallback.dx * lastStep.dx + fallback.dy * lastStep.dy > 0 {
            velocity = fallback
        }
        // The last interval can be cut short by lift. Give the preceding one most weight.
        if let previous, let latest {
            velocity = (oldest ?? previous) * 0.15 + previous * 0.65 + latest * 0.20
        }
        let speed = velocity.length
        guard speed.isFinite, speed > 0 else { return .zero }
        // Honour a slower release when the recogniser still has a reading at lift.
        var limit = distance / Self.minimumDuration
        if reported.length > 0 { limit = min(limit, reported.length) }
        return velocity * min(1, limit / speed)
    }
}

/// The part of a scroll after lift. Both the on-screen surfaces and a physical trackpad
/// coast at the original anchor and zoom, even if the pointer moves.
struct ScrollMomentum: Sendable, Hashable {
    enum Curve: Sendable, Hashable {
        case touch
        case physicalTrackpad

        /// Exponential decay in inverse seconds. Keep the fast rate down to 1,000 view
        /// points/s (80 points in 80 ms), then increase friction gradually on short swipes.
        /// UIKit supplies view points, so WebKit's raw device threshold does not apply.
        func decayRate(at speed: Double) -> Double {
            switch self {
            case .touch: 3
            case .physicalTrackpad: 0.9 * (3 + 7 * max(0, 1 - speed / 1_000))
            }
        }
    }

    private let curve: Curve
    /// Finger speed in points per second needed to start, and below which to stop.
    private static let startSpeed = 120.0
    private static let stopSpeed = 12.0
    /// A finger that rested this long before lifting was stopping.
    static let maximumPause = 0.1

    private struct Coast: Sendable, Hashable {
        var velocity: ViewVector
        var factor: Double
        var position: PixelPoint
        var target: PointerTarget
        /// Only a simulated coast needs a timer.
        var lastTick: Double?
        var hasMoved = false

        mutating func move(by delta: ViewVector, modifiers: KeyModifiers, into out: inout [InteractionEffect]) {
            guard delta != .zero else { return }
            let phase: ScrollEvent.Phase = hasMoved ? .changed : .began
            out.append(target.scroll(at: position, by: delta, momentum: phase, modifiers: modifiers))
            hasMoved = true
        }
    }

    private var coast: Coast?

    init(curve: Curve = .touch) {
        self.curve = curve
    }

    var isActive: Bool { coast != nil }
    var nextDeadline: Double? { coast?.lastTick.map { $0 + GestureEngine.tickInterval } }

    /// Native momentum takes over a simulated coast without a second begin, even if the
    /// source reports its own begin before it has any movement.
    mutating func receive(
        _ phase: ScrollEvent.Phase, delta: ViewVector, at position: PixelPoint,
        context: InteractionContext, into out: inout [InteractionEffect]
    ) {
        guard let target = context.target, coast == nil || coast?.target == target else {
            cancel(context: context, into: &out)
            return
        }
        if phase == .began {
            if coast != nil {
                coast?.lastTick = nil
            } else {
                coast = Coast(velocity: .zero, factor: 1, position: position, target: target, lastTick: nil)
            }
        }
        guard coast?.lastTick == nil else { return }
        coast?.move(by: delta, modifiers: context.modifiers, into: &out)
        if phase == .ended || phase == .cancelled {
            finish(phase, context: context, into: &out)
        }
    }

    mutating func start(
        velocity: ViewVector, lastMove: Double, at time: Double, position: PixelPoint,
        configuration: GestureConfiguration, context: InteractionContext
    ) {
        guard let target = context.target, configuration.momentum,
              time.isFinite, time >= lastMove, time - lastMove <= Self.maximumPause,
              velocity.length.isFinite, velocity.length >= Self.startSpeed
        else { return }
        coast = Coast(
            velocity: velocity, factor: configuration.scrollFactor(in: context),
            position: position, target: target, lastTick: time
        )
    }

    mutating func advance(to time: Double, context: InteractionContext, into out: inout [InteractionEffect]) {
        guard var current = coast, let lastTick = current.lastTick else { return }
        guard context.target == current.target else {
            cancel(context: context, into: &out)
            return
        }
        let elapsed = min(time - lastTick, GestureEngine.maximumTick)
        guard elapsed > 0 else { return }
        // e^(-x) for the small x of one tick, without needing libm.
        let x = curve.decayRate(at: current.velocity.length) * elapsed
        let decay = 1 / (1 + x + x * x / 2)
        let travel = elapsed * (1 + decay) / 2
        let delta = current.velocity * travel * current.factor
        current.velocity = current.velocity * decay
        current.lastTick = time
        current.move(by: delta, modifiers: context.modifiers, into: &out)
        coast = current
        if current.velocity.length < Self.stopSpeed {
            finish(.ended, context: context, into: &out)
        }
    }

    mutating func cancel(context: InteractionContext, into out: inout [InteractionEffect]) {
        finish(.cancelled, context: context, into: &out)
    }

    private mutating func finish(_ phase: ScrollEvent.Phase, context: InteractionContext, into out: inout [InteractionEffect]) {
        guard let coast else { return }
        self.coast = nil
        guard coast.hasMoved else { return }
        let target = coast.target.forScrollEnd(in: context)
        out.append(target.scroll(at: target.clamp(coast.position), momentum: phase, modifiers: context.modifiers))
    }
}

extension PointerTarget {
    /// A resize invalidates the old generation. End on the same display in its new layout.
    func forScrollEnd(in context: InteractionContext) -> PointerTarget {
        guard let current = context.target, current.display == display else { return self }
        return current
    }

    /// Deltas are in remote pixels for precise scrolling and lines for a wheel.
    func scroll(
        at position: PixelPoint, by delta: ViewVector = .zero, isPrecise: Bool = true,
        phase: ScrollEvent.Phase = .none, momentum: ScrollEvent.Phase = .none, modifiers: KeyModifiers
    ) -> InteractionEffect {
        .input(.scroll(ScrollEvent(
            display: display, position: position, deltaX: delta.dx, deltaY: delta.dy,
            isPrecise: isPrecise, phase: phase, momentumPhase: momentum,
            modifiers: modifiers, layoutGeneration: layoutGeneration
        )))
    }
}
