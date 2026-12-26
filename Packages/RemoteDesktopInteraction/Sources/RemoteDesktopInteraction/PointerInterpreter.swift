// Copyright © 2026 Turing Software, LLC
// SPDX-License-Identifier: Apache-2.0

public import RemoteDesktopCore

/// A mouse, a trackpad's system pointer or an Apple Pencil: an *absolute* pointer on the remote
/// display. Where the local pointer is, the remote pointer goes.
///
/// Complements the touch interpreters and shares their ``InteractionContext``: it updates
/// `context.pointer` and reports `.pointerMoved` so the locally drawn cursor follows. The buttons it
/// holds are its own (``heldButtons``); `context.buttons` belongs to the touch interpreters.
///
/// Invariants, checked by the fuzz tests:
/// - The remote machine's idea of the buttons always equals ``heldButtons``.
/// - ``heldButtons`` is empty after `setButtons([])`, after ``cancel(context:)`` and whenever a call
///   found `context.target == nil`.
/// - Each scroll, momentum, magnify or rotate `began` is followed by exactly one `ended` or `cancelled`.
/// - With `context.target == nil` nothing new is sent, but anything already held is still released.
public struct PointerInterpreter: Sendable, Hashable {
    public var configuration: GestureConfiguration

    /// The buttons held down on the remote machine by this interpreter.
    public private(set) var heldButtons: PointerButtons = []

    /// Buttons that are physically down but were not, or are no longer, pressed on the remote machine
    /// because there was nothing to aim at. They stay out until they are physically released.
    private var suppressed: PointerButtons = []
    /// The target the held buttons were pressed on, so they can be released even if it goes away.
    private var pressTarget: PointerTarget?
    /// The last pointer event this interpreter sent: what the remote machine was told.
    private var lastSent: PointerEvent?

    /// A pan supplies velocity in view points per second. A source with its own inertia
    /// supplies momentum phases instead, including `.none` while the fingers are down.
    public enum ScrollSource: Sendable, Hashable {
        case pan(velocity: ViewVector)
        case native(momentum: ScrollEvent.Phase)

        fileprivate var velocity: ViewVector {
            if case .pan(let velocity) = self { return velocity }
            return .zero
        }
    }

    private struct ActiveScroll: Sendable, Hashable {
        var target: PointerTarget
        var position: PixelPoint
        var isPrecise: Bool
        var velocity: TrackpadVelocity
    }

    private var activeScroll: ActiveScroll?
    private var momentum = ScrollMomentum(curve: .physicalTrackpad)

    private enum Transform: Sendable, Hashable {
        case pinch, rotation

        func kind(_ delta: Double) -> GestureEvent.Kind {
            self == .pinch ? .magnify(delta) : .rotate(delta)
        }
    }

    /// A pinch stays local or remote from beginning to end. The two recognisers are exclusive.
    private struct ActiveTransform: Sendable, Hashable {
        var type: Transform
        /// The event that ends the gesture at its original position, or `nil` for a local zoom.
        var remote: GestureEvent?
    }

    private var activeTransform: ActiveTransform?

    private struct Pencil: Sendable, Hashable {
        var id: Int
        /// Whether the tip's press reached the remote machine and is still held.
        var isPressing: Bool
    }

    private var pencil: Pencil?

    public init(configuration: GestureConfiguration = GestureConfiguration()) {
        self.configuration = configuration
    }

    /// No button is held, no gesture is in progress and the pencil is not touching.
    public var isIdle: Bool {
        heldButtons.isEmpty && activeScroll == nil && !momentum.isActive && activeTransform == nil && pencil == nil
    }

    // MARK: Entry points

    /// The system pointer moved over the view with no change of buttons: a hover, or a drag while
    /// buttons are held. Sends nothing when the remote pointer is already there.
    public mutating func move(to location: ViewPoint, context: inout InteractionContext) -> [InteractionEffect] {
        var out: [InteractionEffect] = []
        guard let target = context.target else {
            loseTarget(&context, &out)
            return out
        }
        arrive(at: position(for: location, target, context), target, &context, &out)
        return out
    }

    /// The complete set of mouse buttons now physically held, at a location.
    ///
    /// Moves the pointer there first (with the buttons as they were), then sends one pointer event
    /// per button that changed: releases before presses.
    public mutating func setButtons(
        _ buttons: PointerButtons,
        at location: ViewPoint,
        context: inout InteractionContext
    ) -> [InteractionEffect] {
        var out: [InteractionEffect] = []
        if !buttons.isEmpty { momentum.cancel(context: context, into: &out) }
        suppressed.formIntersection(buttons)
        guard let target = context.target else {
            loseTarget(&context, &out)
            suppressed.formUnion(buttons)
            return out
        }
        let position = position(for: location, target, context)
        arrive(at: position, target, &context, &out)
        change(to: buttons.subtracting(suppressed), at: position, target, &context, &out)
        return out
    }

    /// A scroll step from a wheel or a trackpad, aimed at what is under `location`.
    ///
    /// - Precise sources (`isPrecise` true): `delta` is how far the fingers travelled, in view
    ///   points, as a pan gesture reports it. It is converted to remote pixels exactly as the touch
    ///   interpreters do, honouring ``GestureConfiguration/naturalScrolling`` and
    ///   ``GestureConfiguration/scrollSpeed``: with natural scrolling, fingers moving down give a
    ///   positive `deltaY`.
    /// - Wheels (`isPrecise` false): `delta` counts wheel lines in ``ScrollEvent``'s own convention
    ///   (positive moves content down or right) and is passed through untouched.
    ///
    /// `phase` is `.none` for a wheel notch. For a gesture, pass `.began`, `.changed` and then
    /// `.ended` or `.cancelled`; the position stays where the gesture began. A `.changed` without a
    /// `.began` starts a scroll, a second `.began` cancels the first, and an end without a scroll in
    /// progress is ignored, so the phases that go out are always balanced.
    ///
    /// Only a continuous pan without native inertia opts into coasting. Pass `time` in seconds
    /// on the same monotonic clock as ``advance(to:context:)``.
    public mutating func scroll(
        by delta: ViewVector,
        at location: ViewPoint,
        phase: ScrollEvent.Phase,
        isPrecise: Bool,
        source: ScrollSource = .native(momentum: .none),
        time: Double = 0,
        context: inout InteractionContext
    ) -> [InteractionEffect] {
        var out: [InteractionEffect] = []
        let movement = ViewVector(dx: delta.dx.isFinite ? delta.dx : 0, dy: delta.dy.isFinite ? delta.dy : 0)
        guard let target = context.target else { return cancelScroll(context: context) }
        let distance = isPrecise ? movement * configuration.scrollFactor(in: context) : movement
        if let active = activeScroll, active.target != target {
            endScroll(.cancelled, context, &out)
        }
        if case .native(let step) = source, step != .none {
            endScroll(.ended, context, &out)
            let anchor = position(for: location, target, context)
            momentum.receive(step, delta: distance, at: anchor, context: context, into: &out)
            return out
        }

        switch phase {
        case .none:
            guard distance != .zero else { break }
            momentum.cancel(context: context, into: &out)
            let position = position(for: location, target, context)
            arrive(at: position, target, &context, &out)
            out.append(target.scroll(at: position, by: distance, isPrecise: isPrecise, modifiers: context.modifiers))

        case .began, .changed:
            momentum.cancel(context: context, into: &out)
            if phase == .began { endScroll(.cancelled, context, &out) }
            if var active = activeScroll {
                guard distance != .zero else { break }
                active.isPrecise = isPrecise
                active.velocity.moved(by: movement, reported: source.velocity, at: time)
                activeScroll = active
                out.append(target.scroll(at: active.position, by: distance, isPrecise: isPrecise, phase: .changed, modifiers: context.modifiers))
            } else {
                // Scrolling goes to whatever is under the pointer, so the pointer goes there first.
                let position = position(for: location, target, context)
                arrive(at: position, target, &context, &out)
                activeScroll = ActiveScroll(
                    target: target, position: position, isPrecise: isPrecise,
                    velocity: TrackpadVelocity(first: movement, reported: source.velocity, at: time)
                )
                out.append(target.scroll(at: position, by: distance, isPrecise: isPrecise, phase: .began, modifiers: context.modifiers))
            }

        case .cancelled:
            out += cancelScroll(context: context)

        case .ended:
            guard var active = activeScroll else { break }
            if distance != .zero {
                // The last step arrived together with the end. Ends themselves carry no distance.
                out.append(target.scroll(at: active.position, by: distance, isPrecise: isPrecise, phase: .changed, modifiers: context.modifiers))
                active.velocity.moved(by: movement, reported: source.velocity, at: time)
            }
            endScroll(phase, context, &out)
            guard isPrecise, active.isPrecise, case .pan(let velocity) = source else { break }
            momentum.start(
                velocity: active.velocity.release(reported: velocity),
                lastMove: active.velocity.lastMove, at: time, position: active.position,
                configuration: configuration, context: context, into: &out
            )
        }
        return out
    }

    /// The next momentum tick, in seconds on the clock used for pan events.
    public var nextDeadline: Double? { momentum.nextDeadline }

    /// Advances a physical trackpad flick after the fingers lift.
    public mutating func advance(to time: Double, context: InteractionContext) -> [InteractionEffect] {
        var out: [InteractionEffect] = []
        momentum.advance(to: time, context: context, into: &out)
        return out
    }

    /// Stops the scroll without releasing mouse buttons or the Pencil.
    public mutating func cancelScroll(context: InteractionContext) -> [InteractionEffect] {
        var out: [InteractionEffect] = []
        endScroll(.cancelled, context, &out)
        momentum.cancel(context: context, into: &out)
        return out
    }

    /// A trackpad pinch, as a scale factor since the previous step. Zooms the view when the
    /// remote machine cannot take gestures. A source without phases gives one complete step.
    public mutating func magnify(
        by factor: Double,
        at location: ViewPoint,
        phase: ScrollEvent.Phase = .none,
        context: inout InteractionContext
    ) -> [InteractionEffect] {
        let delta = factor.isFinite && factor > 0 ? factor - 1 : 0
        return transform(.pinch, delta: delta, at: location, phase: phase, context: &context)
    }

    /// A trackpad turn in clockwise radians since the previous step. The Mac takes
    /// counter-clockwise degrees.
    public mutating func rotate(
        by radians: Double,
        at location: ViewPoint,
        phase: ScrollEvent.Phase,
        context: inout InteractionContext
    ) -> [InteractionEffect] {
        let degrees = -radians * 180 / .pi
        return transform(.rotation, delta: degrees.isFinite ? degrees : 0, at: location, phase: phase, context: &context)
    }

    private mutating func transform(
        _ type: Transform, delta: Double, at location: ViewPoint, phase: ScrollEvent.Phase, context: inout InteractionContext
    ) -> [InteractionEffect] {
        var out: [InteractionEffect] = []
        let starts = phase == .began || phase == .none
        let ends = phase == .ended || phase == .none
        if starts {
            out += cancelScroll(context: context)
            out += cancelTransform()
            if configuration.forwardsGestures, let target = context.target {
                let anchor = position(for: location, target, context)
                arrive(at: anchor, target, &context, &out)
                let end = GestureEvent(kind: type.kind(0), phase: .ended, display: target.display, position: anchor, layoutGeneration: target.layoutGeneration)
                activeTransform = ActiveTransform(type: type, remote: end)
            } else if type == .pinch {
                activeTransform = ActiveTransform(type: type, remote: nil)
            }
        }
        // After a cancellation (for example, losing focus) ignore the rest of that gesture.
        guard let active = activeTransform, active.type == type else { return out }
        if phase == .cancelled { return cancelTransform() }
        if let end = active.remote {
            guard configuration.forwardsGestures, let target = context.target,
                  target.display == end.display, target.layoutGeneration == end.layoutGeneration
            else { return cancelTransform() }
            if starts || delta != 0 {
                var step = end
                step.phase = starts ? .began : .changed
                step.kind = type.kind(delta)
                out.append(.input(.gesture(step)))
            }
            if ends { out.append(.input(.gesture(end))) }
        } else if delta != 0, location.x.isFinite, location.y.isFinite {
            let before = context.viewport
            context.viewport.zoom(by: 1 + delta, around: location)
            if context.viewport != before { out.append(.viewportChanged) }
        }
        if ends { activeTransform = nil }
        return out
    }

    /// Stops just the trackpad pinch or rotation, leaving held buttons and scrolling alone.
    public mutating func cancelTransform() -> [InteractionEffect] {
        defer { activeTransform = nil }
        guard var event = activeTransform?.remote else { return [] }
        event.phase = .cancelled
        return [.input(.gesture(event))]
    }

    /// The tip of an Apple Pencil. `began` moves the pointer there and presses the primary button,
    /// `moved` drags, `ended` releases at the final location, `cancelled` releases where the pointer
    /// is. Pencil hover uses ``move(to:context:)``.
    ///
    /// One pencil at a time: samples with another `id` are ignored until the first one lifts.
    public mutating func pencil(_ sample: TouchSample, context: inout InteractionContext) -> [InteractionEffect] {
        var out: [InteractionEffect] = []
        if let current = pencil, current.id != sample.id { return out }

        switch sample.phase {
        case .began where pencil == nil:
            momentum.cancel(context: context, into: &out)
            pencil = Pencil(id: sample.id, isPressing: false)
            guard let target = context.target else {
                loseTarget(&context, &out)
                break
            }
            let position = position(for: sample.location, target, context)
            arrive(at: position, target, &context, &out)
            change(to: heldButtons.union(.primary), at: position, target, &context, &out)
            pencil?.isPressing = true

        case .began, .moved:
            // Without a press (no target when the tip landed, or it went away) the pencil does nothing.
            guard let current = pencil, current.isPressing else { break }
            guard let target = context.target, heldButtons.contains(.primary) else {
                pencil?.isPressing = false
                if context.target == nil { loseTarget(&context, &out) }
                break
            }
            arrive(at: position(for: sample.location, target, context), target, &context, &out)

        case .ended:
            guard let current = pencil else { break }
            pencil = nil
            guard current.isPressing, heldButtons.contains(.primary) else { break }
            guard let target = context.target else {
                loseTarget(&context, &out)
                break
            }
            let position = position(for: sample.location, target, context)
            arrive(at: position, target, &context, &out)
            change(to: heldButtons.subtracting(.primary), at: position, target, &context, &out)

        case .cancelled:
            guard let current = pencil else { break }
            pencil = nil
            guard current.isPressing, heldButtons.contains(.primary) else { break }
            guard let target = context.target else {
                loseTarget(&context, &out)
                break
            }
            change(to: heldButtons.subtracting(.primary), at: target.clamp(context.pointer), target, &context, &out)
        }
        return out
    }

    /// Abandons whatever is in progress: cancels gestures, releases every held button
    /// with one pointer event at the pointer's position, and forgets the pencil. Afterwards the
    /// interpreter is as new; a button that is still physically down is pressed again by the next
    /// ``setButtons(_:at:context:)`` that names it.
    public mutating func cancel(context: inout InteractionContext) -> [InteractionEffect] {
        var out = cancelScroll(context: context)
        out += cancelTransform()
        releaseButtons(&context, &out)
        suppressed = []
        pencil = nil
        return out
    }

    // MARK: Pointer output

    /// The remote position under a view location, always a valid pixel of the target.
    private func position(for location: ViewPoint, _ target: PointerTarget, _ context: InteractionContext) -> PixelPoint {
        guard location.x.isFinite, location.y.isFinite else { return target.clamp(context.pointer) }
        return target.clamp(context.viewport.remotePoint(for: location))
    }

    /// Puts the pointer at `position` with the buttons as they are, unless the remote machine has
    /// already been told exactly that.
    private mutating func arrive(
        at position: PixelPoint,
        _ target: PointerTarget,
        _ context: inout InteractionContext,
        _ out: inout [InteractionEffect]
    ) {
        let event = PointerEvent(
            display: target.display,
            position: position,
            buttons: heldButtons,
            layoutGeneration: target.layoutGeneration
        )
        if event == lastSent, context.pointer == position { return }
        send(event, target, &context, &out)
    }

    /// Changes the held buttons one at a time, releases first, without moving.
    private mutating func change(
        to wanted: PointerButtons,
        at position: PixelPoint,
        _ target: PointerTarget,
        _ context: inout InteractionContext,
        _ out: inout [InteractionEffect]
    ) {
        guard wanted != heldButtons else { return }
        var buttons = heldButtons
        for pressing in [false, true] {
            for bit in 0..<PointerButtons.RawValue.bitWidth {
                let button = PointerButtons(rawValue: 1 << PointerButtons.RawValue(bit))
                guard buttons.contains(button) != wanted.contains(button), wanted.contains(button) == pressing else { continue }
                if pressing { buttons.insert(button) } else { buttons.remove(button) }
                send(
                    PointerEvent(display: target.display, position: position, buttons: buttons, layoutGeneration: target.layoutGeneration),
                    target,
                    &context,
                    &out
                )
            }
        }
    }

    private mutating func send(
        _ event: PointerEvent,
        _ target: PointerTarget,
        _ context: inout InteractionContext,
        _ out: inout [InteractionEffect]
    ) {
        if event.position != context.pointer {
            context.pointer = event.position
            out.append(.pointerMoved)
        }
        heldButtons = event.buttons
        pressTarget = event.buttons.isEmpty ? nil : target
        lastSent = event
        out.append(.input(.pointer(event)))
    }

    /// There is nothing to aim at: nothing new may be pressed, and nothing may stay pressed.
    private mutating func loseTarget(_ context: inout InteractionContext, _ out: inout [InteractionEffect]) {
        out += cancelScroll(context: context)
        out += cancelTransform()
        suppressed.formUnion(heldButtons)
        if pencil != nil { pencil?.isPressing = false }
        releaseButtons(&context, &out)
    }

    private mutating func releaseButtons(_ context: inout InteractionContext, _ out: inout [InteractionEffect]) {
        defer { pressTarget = nil }
        guard !heldButtons.isEmpty else { return }
        heldButtons = []
        // Prefer the live target; fall back to the one the press went to, which the back end may
        // discard as stale — the caller's `releaseAll` covers that case.
        guard let target = context.target ?? pressTarget else {
            lastSent = nil
            return
        }
        let event = PointerEvent(
            display: target.display,
            position: target.clamp(context.pointer),
            buttons: [],
            layoutGeneration: target.layoutGeneration
        )
        lastSent = event
        out.append(.input(.pointer(event)))
    }

    // MARK: Scroll output

    private mutating func endScroll(
        _ phase: ScrollEvent.Phase,
        _ context: InteractionContext,
        _ out: inout [InteractionEffect]
    ) {
        guard let active = activeScroll else { return }
        activeScroll = nil
        let target = active.target.forScrollEnd(in: context)
        out.append(target.scroll(at: target.clamp(active.position), isPrecise: active.isPrecise, phase: phase, modifiers: context.modifiers))
    }
}
