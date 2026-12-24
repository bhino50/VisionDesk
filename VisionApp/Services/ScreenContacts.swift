import CoreGraphics
import Foundation

/// Decide from one system contact. A click is complete on release. Two quick
/// clicks use macOS's native click count, so the first one never waits for a second.
@MainActor
final class ScreenContacts<ID: Hashable> {
    enum Phase { case active, ended, cancelled }

    enum Action: Equatable {
        case aim(CGPoint)
        case tap(CGPoint)
        case secondary(CGPoint)
        case pan(UUID, ScreenInteractionMode, CGPoint, CGPoint, CGSize, Bool)
        case cancel(UUID)
        case ignore
    }

    private struct Contact {
        let id: ID
        let token: UUID
        let start: CGPoint
        let started: TimeInterval
        let mode: ScreenInteractionMode
        let generation: UInt64
        var lastTime: TimeInterval
        var pan: ScreenInteractionMode?
        /// Travel began before the hold was recognized, so this stroke can only scroll.
        var movedBeforeHold = false
    }

    private var contact: Contact?
    private var retired = Set<ID>()
    private var previousTap: (point: CGPoint, at: TimeInterval, generation: UInt64)?
    private var suppressUntilEnd = false
    /// Counts completed system gestures, so a late cleanup cannot reach into the next one.
    private var collection: UInt64 = 0
    var hasContact: Bool { contact != nil }
    var current: (collection: UInt64, token: UUID?) { (collection, contact?.token) }

    /// An overlapping hand cannot take over a gesture after its owner lifts.
    /// Cap state even if a recognizer never receives a terminal notification.
    private func retire(_ id: ID) {
        if retired.count < 32 { retired.insert(id) }
        else { suppressUntilEnd = true }
    }

    func cancel() -> UUID? {
        previousTap = nil
        guard let old = contact else { return nil }
        retire(old.id)
        contact = nil
        return old.token
    }

    func finishCollection() -> UUID? {
        let token = contact?.token
        if token != nil { previousTap = nil }
        contact = nil
        retired.removeAll(keepingCapacity: true)
        suppressUntilEnd = false
        collection &+= 1
        return token
    }

    /// Ends a system gesture that was reset without completing. SwiftUI reports completion only
    /// for gestures that succeed, so without this a cancelled pinch would keep its Mac button
    /// down and refuse every later one. Does nothing once that gesture completed normally or
    /// another contact took its place.
    func abandonCollection(_ observed: (collection: UInt64, token: UUID?)) -> UUID? {
        guard observed.collection == collection, observed.token == contact?.token else { return nil }
        return finishCollection()
    }

    func accept(id: ID, phase: Phase, location: CGPoint, at time: TimeInterval,
                mode: ScreenInteractionMode, generation: UInt64, eligible: Bool) -> Action {
        if let current = contact, current.id != id {
            retire(id)
            return .ignore
        }
        guard !retired.contains(id) else { return .ignore }
        guard eligible, time.isFinite, location.x.isFinite, location.y.isFinite, phase != .cancelled else {
            if let token = cancel() { return .cancel(token) }
            retire(id)
            return .ignore
        }
        if contact == nil {
            guard !suppressUntilEnd, phase == .active else { retire(id); return .ignore }
            contact = Contact(id: id, token: UUID(), start: location, started: time,
                              mode: mode, generation: generation, lastTime: time,
                              pan: mode == .interact || mode == .scroll ? mode : nil)
        }
        guard var current = contact else { return .ignore }
        guard current.generation == generation, current.mode == mode, time >= current.lastTime else {
            _ = cancel()
            return .cancel(current.token)
        }
        current.lastTime = time
        let elapsed = time - current.started
        let delta = CGSize(width: location.x - current.start.x, height: location.y - current.start.y)
        let distance = hypot(delta.width, delta.height)
        let ended = phase == .ended
        if elapsed < ScreenGesturePolicy.dragHoldDuration, distance > ScreenGesturePolicy.holdSlop {
            current.movedBeforeHold = true
        }
        // Hand jitter at release must not move the intended target. Once a pan has
        // begun it keeps its mapping, even after the hold threshold or a reversal.
        if current.pan == nil, distance >= ScreenGesturePolicy.pointerPanThreshold {
            // A slow scroll crosses the threshold late. Only a hand that first held still drags.
            let pan = mode == .pointer ? .pointer : ScreenGesturePolicy.panMode(
                holdRecognized: elapsed >= ScreenGesturePolicy.dragHoldDuration && !current.movedBeforeHold)
            // Opening the fingers can jerk the hand. A drag that would begin on the release
            // itself was never made, so that contact stays the click it already was.
            if !(ended && pan == .direct) { current.pan = pan }
        }
        if ended {
            retire(id)
            contact = nil
        } else {
            contact = current
        }
        if let pan = current.pan {
            previousTap = nil
            return .pan(current.token, pan, current.start, location, delta, ended)
        }
        guard ended else { return .aim(current.start) }
        if elapsed >= ScreenGesturePolicy.secondaryHoldDuration {
            previousTap = nil
            return .secondary(current.start)
        }
        var target = current.start
        if mode == .direct, let tap = previousTap, tap.generation == generation,
           current.started >= tap.at, time - tap.at <= 0.34,
           hypot(target.x - tap.point.x, target.y - tap.point.y) <= 6 {
            target = tap.point
        }
        previousTap = (target, time, generation)
        return .tap(target)
    }
}
