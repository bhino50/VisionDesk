import Foundation
import DeskCore

/// Each display owns two queue slots. An overloaded stream cannot starve the
/// keyframe another display needs; a keyframe always replaces its own pending chain.
final class OrderedVideoDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UInt32: [EncodedVideoFrame]] = [:]
    private var dropped = Set<UInt32>()
    private var needsKeyframe = Set<UInt32>()
    private var scheduled = false
    private let deliver: @MainActor @Sendable ([(UInt32, EncodedVideoFrame)], Set<UInt32>) -> Void
    init(deliver: @escaping @MainActor @Sendable ([(UInt32, EncodedVideoFrame)], Set<UInt32>) -> Void) { self.deliver = deliver }
    func submit(id: UInt32, frame: EncodedVideoFrame) {
        lock.lock()
        if frame.isKeyframe { pending[id] = []; needsKeyframe.remove(id) }
        if needsKeyframe.contains(id) {
            // Report every skipped frame: the first request may fall inside the keyframe limiter.
            dropped.insert(id)
        } else if pending[id, default: []].count >= 2 {
            dropped.insert(id); needsKeyframe.insert(id); pending[id] = []
        } else { pending[id, default: []].append(frame) }
        let launch = !scheduled
        scheduled = true
        lock.unlock()
        if launch { Task { @MainActor [self] in drain() } }
    }
    @MainActor private func drain() {
        lock.lock()
        let frames = pending.keys.sorted().flatMap { id in pending[id, default: []].map { (id, $0) } }
        let losses = dropped
        pending.removeAll(keepingCapacity: true); dropped.removeAll(); scheduled = false
        lock.unlock()
        deliver(frames, losses)
    }
}

/// A transport refusal breaks this display's reference chain. Keep predicted frames off the
/// wire until a replacement keyframe was actually accepted, independently for every screen.
struct VideoSendRecovery {
    private var needsKeyframe = Set<UInt32>()
    var waiting: Set<UInt32> { needsKeyframe }

    mutating func requireKeyframes(for displays: [UInt32]) { needsKeyframe.formUnion(displays) }
    func allows(id: UInt32, isKeyframe: Bool) -> Bool { isKeyframe || !needsKeyframe.contains(id) }
    mutating func record(id: UInt32, isKeyframe: Bool, sent: Bool) {
        if !sent { needsKeyframe.insert(id) }
        else if isKeyframe { needsKeyframe.remove(id) }
    }
}


/// Window hints normally arrive before any input. If a scene opens before
/// its display binding arrives, restore the touched screen's full rate while
/// the client catches up. Only already accepted input can make this request.
struct DisplayDemand {
    private var reported: Set<UInt32>?
    private var recentInput: [UInt32: TimeInterval] = [:]

    var expanded: Set<UInt32>? {
        reported.map { $0.union(recentInput.keys) }
    }

    mutating func update(_ ids: Set<UInt32>, available: Set<UInt32>) -> Bool {
        guard ids.isSubset(of: available) else { return false }
        let old = expanded
        reported = ids
        recentInput.removeAll(keepingCapacity: true)
        return expanded != old
    }

    mutating func acceptedInput(on id: UInt32, at now: TimeInterval) -> Bool {
        guard let reported, !reported.contains(id) else { return false }
        return recentInput.updateValue(now, forKey: id) == nil
    }

    mutating func expire(at now: TimeInterval) -> Bool {
        guard !recentInput.isEmpty else { return false }
        let count = recentInput.count
        recentInput = recentInput.filter { now - $0.value < 4 }
        return recentInput.count != count
    }
}

/// Consecutive H.264 frames share reference state, so drop work before encoding.
/// Keep a short, per-display window of frames actually sent to this peer.
/// A decoded frame acknowledges its predecessors, including skipped receipts.
struct VideoPacer {
    private(set) var pending: [UInt64] = []
    private(set) var accepted: UInt64?
    private var sentAt: [TimeInterval] = []
    private(set) var lastRoundTrip: TimeInterval?
    static let window = 6
    static let maximumPending = 16

    static func frameRate(screens: Int, remote: Bool, quality: DisplayQuality, target: TargetFrameRate = .auto) -> Int {
        if remote { return 30 }
        if quality == .efficient { return screens <= 1 ? 60 : 30 }
        let cap = target == .auto ? 90 : target.rawValue
        if screens <= 1 { return cap }
        if screens == 2 { return min(cap, target == .fps120 ? 90 : 60) }
        return min(cap, 60)
    }

    /// An unnegotiated client gets full-size streams. Overview tiles refresh
    /// at 4 Hz on the headset and have no use for full-rate full-size decodes.
    static func requestedRate(id: UInt32, displays: Set<UInt32>, expanded: Set<UInt32>?,
                              remote: Bool, quality: DisplayQuality,
                              target: TargetFrameRate = .auto) -> Int {
        let visible = expanded?.intersection(displays) ?? displays
        guard visible.contains(id) else { return 4 }
        return frameRate(screens: visible.count, remote: remote, quality: quality, target: target)
    }

    mutating func sent(_ sequence: UInt64, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let previous = pending.last ?? accepted, sequence <= previous { return }
        if pending.count == Self.maximumPending { pending.removeFirst(); sentAt.removeFirst() }
        sentAt.append(now)
        pending.append(sequence)
    }

    @discardableResult
    mutating func decoded(_ sequence: UInt64, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let position = pending.firstIndex(of: sequence) else { return false }
        lastRoundTrip = max(0, now - sentAt[position])
        sentAt.removeFirst(position + 1)
        pending.removeFirst(position + 1)
        accepted = sequence
        return true
    }

    /// A peer that has not negotiated receipts keeps the old cadence.
    /// Probe an overloaded link without building up a queue of old pictures.
    var interval: TimeInterval {
        if pending.count >= 12 { return 0.25 }
        if pending.count >= 10 { return 0.08 }
        if pending.count >= 8 { return 0.04 }
        if pending.count >= Self.window { return 0.02 }
        return 0
    }
}
