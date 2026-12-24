import Combine
import DeskCore
import Foundation
import SwiftUI
import UIKit

/// One native scene for the overview and for each physical Mac display. Reserve an opening
/// before SwiftUI constructs it, so rapid taps cannot enqueue duplicate windows.
@MainActor
final class DeskWindowRegistry: ObservableObject {
    enum Key: Hashable, Comparable {
        case overview
        case display(UInt32)

        static func < (lhs: Key, rhs: Key) -> Bool {
            switch (lhs, rhs) {
            case (.overview, .overview): return false
            case (.overview, .display): return true
            case (.display, .overview): return false
            case (.display(let a), .display(let b)): return a < b
            }
        }
    }

    struct Entry: Equatable {
        let owner: UUID
        let sessionID: String
    }

    struct PendingPlacement: Equatable, Sendable {
        let slot: SavedWorkspace.PlacementSlot
        let size: CGSize?
    }

    struct ResizeRequest: Equatable, Sendable {
        let token: UUID
        let size: CGSize
    }

    static let minimumWindowDimension: CGFloat = 100
    static let maximumWindowDimension: CGFloat = 4096

    static func isValidWindowSize(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite
            && size.width >= minimumWindowDimension && size.width <= maximumWindowDimension
            && size.height >= minimumWindowDimension && size.height <= maximumWindowDimension
    }

    let savedScreens: SavedScreenSetStore
    @Published private(set) var entries: [Key: Entry] = [:]
    @Published private(set) var message: String?
    @Published private(set) var windowSizes: [UInt32: CGSize] = [:]
    @Published private(set) var screenOptions: [UInt32: SavedWorkspace.ScreenOptions] = [:]
    @Published private(set) var resizeRequests: [UInt32: ResizeRequest] = [:]
    @Published private(set) var plannedOptionsToken: [UInt32: UUID] = [:]
    private(set) var lastPlannedSlot: SavedWorkspace.PlacementSlot?
    private var plannedOptions: [UInt32: SavedWorkspace.ScreenOptions] = [:]
    private var plannedPlacements: [PendingPlacement] = []
    private var openOrder: [UInt32] = []
    private struct Opening { let started: TimeInterval; let token: UUID }
    @Published private var pending: [Key: Opening] = [:]
    private var cancelledDisplayOpenings: Set<Key> = []
    private static let maximumRetainedTokens = 256
    private static let maximumRetainedTokenKeys = 64
    private struct TokenBucket {
        var tokens: Set<UUID> = []
        var order: [UUID] = []

        @discardableResult
        mutating func insert(_ token: UUID, limit: Int) -> UUID? {
            guard tokens.insert(token).inserted else { return nil }
            order.append(token)
            guard order.count > limit else { return nil }
            let evicted = order.removeFirst()
            tokens.remove(evicted)
            return evicted
        }

        mutating func remove(_ token: UUID) {
            guard tokens.remove(token) != nil else { return }
            order.removeAll { $0 == token }
        }

        var isEmpty: Bool { tokens.isEmpty }
    }
    // A native creation can arrive for the first time after Close All and a new open.
    // Session IDs do not exist yet at cancellation, so retain cancelled request IDs per key
    // (bounded per key and across keys) so one display's churn cannot evict another's.
    private var cancelledOpeningTokens: [Key: TokenBucket] = [:]
    private var cancelledOpeningKeyOrder: [Key] = []
    // A drag may be abandoned before UIKit requests a scene. Track its intent separately
    // so it never reserves the button's creation/debounce slot.
    private var dragOpeningTokens: [Key: TokenBucket] = [:]
    private var dragOpeningKeyOrder: [Key] = []
    private var acceptedOpeningTokens: [String: UUID] = [:]
    // A native destruction request is asynchronous. An explicit new opening may clear
    // the display cancellation, but cannot make an already rejected scene its owner.
    private var rejectedSessionIDs: Set<String> = []
    private var closingSessions = Set<String>()
    private var displayQueue: [(id: UInt32, create: (UInt32) -> Void)] = []
    private var sessions: [String: UISceneSession] = [:]
    private var sceneDisconnectObserver: AnyCancellable?
    private let now: () -> TimeInterval
    var activate: (String) -> Void
    var destroy: (String) -> Void

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         activate: ((String) -> Void)? = nil, destroy: ((String) -> Void)? = nil,
         savedScreens: SavedScreenSetStore? = nil) {
        self.savedScreens = savedScreens ?? SavedScreenSetStore()
        self.now = now
        self.activate = activate ?? { _ in }
        self.destroy = destroy ?? { _ in }
        if activate == nil {
            self.activate = { [weak self] id in
                guard let self else { return }
                let captured = self.entries.filter { $0.value.sessionID == id }
                guard let session = self.sessions[id] else {
                    self.activationFailed(captured)
                    return
                }
                UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session)) { [weak self] _ in
                    self?.activationFailed(captured)
                }
            }
        }
        sceneDisconnectObserver = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
            .sink { [weak self] notification in
                guard let scene = notification.object as? UIScene else { return }
                let id = scene.session.persistentIdentifier
                Task { @MainActor [weak self] in self?.sceneDisconnected(id) }
            }
        if destroy == nil {
            self.destroy = { [weak self] id in
                guard let session = self?.sessions[id] else { self?.sceneDisconnected(id); return }
                UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { [weak self] _ in
                    self?.closingSessions.remove(id)
                    if let key = self?.entries.first(where: { $0.value.sessionID == id })?.key {
                        self?.cancelledDisplayOpenings.remove(key)
                    }
                    self?.message = "This window could not be closed. Use its system close button."
                }
            }
        }
    }

    /// A failed request must only invalidate the registration it actually attempted.
    func activationFailed(_ captured: [Key: Entry]) {
        var removed = false
        for (key, entry) in captured where entries[key] == entry {
            entries[key] = nil
            removeFromOpenOrder(key)
            releaseSession(entry.sessionID)
            removed = true
        }
        if removed {
            message = "This window could not be opened. Choose the screen again to open a new window."
        }
    }

    func sceneDisconnected(_ id: String) {
        closingSessions.remove(id)
        rejectedSessionIDs.remove(id)
        acceptedOpeningTokens[id] = nil
        for key in entries.keys.filter({ entries[$0]?.sessionID == id }) {
            entries[key] = nil
            removeFromOpenOrder(key)
        }
        sessions[id] = nil
    }

    var openDisplayCount: Int {
        entries.keys.filter { if case .display = $0 { return true }; return false }.count
    }

    var hasDisplayWindowsOrOpenings: Bool {
        !displayQueue.isEmpty || openDisplayCount > 0 || pending.keys.contains { if case .display = $0 { return true }; return false }
    }

    func isOpen(_ id: UInt32) -> Bool { entries[.display(id)] != nil }

    func openDisplayIDsInOrder() -> [UInt32] {
        openOrder.filter { entries[.display($0)] != nil }
    }

    func recordWindowSize(_ size: CGSize, for displayID: UInt32) {
        guard displayID > 0, Self.isValidWindowSize(size) else { return }
        if let existing = windowSizes[displayID],
           abs(existing.width - size.width) <= 1,
           abs(existing.height - size.height) <= 1 {
            return
        }
        windowSizes[displayID] = size
    }

    func recordScreenOptions(_ options: SavedWorkspace.ScreenOptions, for displayID: UInt32) {
        guard displayID > 0, screenOptions[displayID] != options else { return }
        screenOptions[displayID] = options
    }

    func consumePlannedOptions(for displayID: UInt32) -> SavedWorkspace.ScreenOptions? {
        guard displayID > 0 else { return nil }
        let options = plannedOptions.removeValue(forKey: displayID)
        if plannedOptionsToken[displayID] != nil {
            plannedOptionsToken.removeValue(forKey: displayID)
        }
        return options
    }

    private func setPlannedOptions(_ options: SavedWorkspace.ScreenOptions, for displayID: UInt32) {
        guard displayID > 0 else { return }
        plannedOptions[displayID] = options
        plannedOptionsToken[displayID] = UUID()
    }

    private func clearPlannedOptions(for displayID: UInt32) {
        if plannedOptions[displayID] != nil {
            plannedOptions.removeValue(forKey: displayID)
        }
        if plannedOptionsToken[displayID] != nil {
            plannedOptionsToken.removeValue(forKey: displayID)
        }
    }

    func requestWindowSize(_ size: CGSize, for displayID: UInt32) {
        guard displayID > 0, Self.isValidWindowSize(size) else { return }
        resizeRequests[displayID] = ResizeRequest(token: UUID(), size: size)
    }

    func enqueuePlacements(_ items: [(UInt32, PendingPlacement, SavedWorkspace.ScreenOptions?)]) {
        for (displayID, placement, options) in items {
            plannedPlacements.append(placement)
            if displayID > 0, let options {
                setPlannedOptions(options, for: displayID)
            }
        }
    }

    func nextPlannedPlacement() -> PendingPlacement? {
        guard !plannedPlacements.isEmpty else {
            lastPlannedSlot = nil
            return nil
        }
        let next = plannedPlacements.removeFirst()
        lastPlannedSlot = next.slot
        return next
    }

    func openAllArranged(displays: [DisplayInfo],
                         arrangement: SavedWorkspace.Arrangement = .matchMac,
                         using opener: OpenWindowAction) {
        let arranged = SavedScreenSetStore.orderedAndSlotted(displays: displays, arrangement: arrangement)
        guard !arranged.isEmpty else { return }
        var placements: [(UInt32, PendingPlacement, SavedWorkspace.ScreenOptions?)] = []
        var ids: [UInt32] = []
        var seen = Set<UInt32>()
        for (id, slot) in arranged where id > 0 && seen.insert(id).inserted {
            ids.append(id)
            if needsWindowCreation(id) {
                placements.append((id, PendingPlacement(slot: slot, size: nil), nil))
            }
        }
        guard !ids.isEmpty else { return }
        enqueuePlacements(placements)
        DisplayWindowActivity.open(displayIDs: ids, registry: self, using: opener)
    }

    func restoreWorkspace(_ workspace: SavedWorkspace, displays: [DisplayInfo], using opener: OpenWindowAction) {
        restoreWorkspace(workspace, displays: displays) { ids in
            DisplayWindowActivity.open(displayIDs: ids, registry: self, using: opener)
        }
    }

    func restoreWorkspace(_ workspace: SavedWorkspace, displays: [DisplayInfo], open: ([UInt32]) -> Void) {
        let resolved = savedScreens.resolve(workspace, displays: displays)
        guard !resolved.isEmpty else { return }
        let resolvedIDs = Set(resolved.map(\.displayID))
        if workspace.closeOthers {
            for key in entries.keys.sorted() {
                if case .display(let id) = key, !resolvedIDs.contains(id) {
                    close(key)
                }
            }
        }
        var placements: [(UInt32, PendingPlacement, SavedWorkspace.ScreenOptions?)] = []
        var ids: [UInt32] = []
        var seen = Set<UInt32>()
        for screen in resolved where screen.displayID > 0 && seen.insert(screen.displayID).inserted {
            let id = screen.displayID
            ids.append(id)
            if isOpen(id) || !needsWindowCreation(id) {
                if let size = screen.windowSize {
                    requestWindowSize(size, for: id)
                }
                setPlannedOptions(screen.options, for: id)
            } else {
                let validSize = screen.windowSize.flatMap { Self.isValidWindowSize($0) ? $0 : nil }
                placements.append((id, PendingPlacement(slot: screen.slot, size: validSize), screen.options))
            }
        }
        guard !ids.isEmpty else { return }
        enqueuePlacements(placements)
        open(ids)
    }

    private func needsWindowCreation(_ id: UInt32) -> Bool {
        let key = Key.display(id)
        if entries[key] != nil { return false }
        if let opening = pending[key], now() - opening.started < 5 { return false }
        return !displayQueue.contains(where: { $0.id == id })
    }

    private func recordOpenOrder(_ key: Key) {
        guard case .display(let id) = key, id > 0, !openOrder.contains(id) else { return }
        openOrder.append(id)
    }

    private func removeFromOpenOrder(_ key: Key) {
        guard case .display(let id) = key else { return }
        openOrder.removeAll { $0 == id }
        if resizeRequests[id] != nil {
            resizeRequests[id] = nil
        }
        clearPlannedOptions(for: id)
        if openOrder.isEmpty {
            lastPlannedSlot = nil
        }
    }

    /// SwiftUI computes placement from the windows already attached to the scene.
    /// Opening siblings in the same update gives them the same placement. Let
    /// each anchor register before asking the system for the next value window.
    func openDisplays(_ ids: [UInt32], create: @escaping (UInt32) -> Void) {
        for id in ids where id > 0 {
            let key = Key.display(id)
            if entries[key] != nil || pending[key] != nil {
                open(key) { create(id) }
            } else if !displayQueue.contains(where: { $0.id == id }) {
                displayQueue.append((id, create))
            }
        }
        advanceDisplayQueue()
    }

    private func advanceDisplayQueue() {
        while !displayQueue.isEmpty {
            guard !pending.contains(where: { key, opening in
                if case .display = key { return now() - opening.started < 5 }
                return false
            }) else { return }
            let next = displayQueue.removeFirst()
            open(.display(next.id)) { next.create(next.id) }
        }
    }

    func cancelQueuedDisplays() {
        for queued in displayQueue {
            clearPlannedOptions(for: queued.id)
        }
        displayQueue.removeAll()
        plannedPlacements.removeAll()
        lastPlannedSlot = nil
    }

    func open(_ key: Key, create: () -> Void) {
        message = nil
        cancelledDisplayOpenings.remove(key)
        retireDragOpenings(for: key)
        if let existing = entries[key] {
            if !closingSessions.contains(existing.sessionID) { activate(existing.sessionID) }
            return
        }
        // A failed native creation must not permanently disable a screen's button.
        if let opening = pending[key], now() - opening.started < 5 { return }
        if let previous = pending[key] { recordCancelledToken(previous.token, for: key) }
        let token = UUID()
        pending[key] = Opening(started: now(), token: token)
        create()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.creationFailed(key, token: token)
        }
    }

    /// Every drag carries an identity, even when its screen already exists. A delayed
    /// drop after Close All must not turn into a new opening merely because that scene closed.
    func reserveDragOpening(_ key: Key) -> UUID {
        message = nil
        cancelledDisplayOpenings.remove(key)
        // Building a drag provider must not activate another scene or disturb the drag.
        let token = UUID()
        var bucket = dragOpeningTokens[key] ?? TokenBucket()
        if let evicted = bucket.insert(token, limit: Self.maximumRetainedTokens) {
            recordCancelledToken(evicted, for: key)
        }
        dragOpeningTokens[key] = bucket
        Self.touch(key, in: &dragOpeningKeyOrder)
        if dragOpeningKeyOrder.count > Self.maximumRetainedTokenKeys {
            retireDragOpenings(for: dragOpeningKeyOrder.removeFirst())
        }
        return token
    }

    private static func touch(_ key: Key, in order: inout [Key]) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private func recordCancelledToken(_ token: UUID, for key: Key) {
        var bucket = cancelledOpeningTokens[key] ?? TokenBucket()
        guard !bucket.tokens.contains(token) else { return }
        bucket.insert(token, limit: Self.maximumRetainedTokens)
        cancelledOpeningTokens[key] = bucket
        Self.touch(key, in: &cancelledOpeningKeyOrder)
        if cancelledOpeningKeyOrder.count > Self.maximumRetainedTokenKeys {
            cancelledOpeningTokens[cancelledOpeningKeyOrder.removeFirst()] = nil
        }
    }

    private func isCancelledToken(_ token: UUID, for key: Key) -> Bool {
        if cancelledOpeningTokens[key]?.tokens.contains(token) == true { return true }
        return cancelledOpeningTokens.values.contains { $0.tokens.contains(token) }
    }

    private func retireDragOpenings(for key: Key) {
        dragOpeningKeyOrder.removeAll { $0 == key }
        guard let bucket = dragOpeningTokens.removeValue(forKey: key) else { return }
        for token in bucket.order { recordCancelledToken(token, for: key) }
    }

    func openingToken(for key: Key) -> UUID? { pending[key]?.token }

    func creationFailed(_ key: Key, token: UUID) {
        guard entries[key] == nil, pending[key]?.token == token else { return }
        recordCancelledToken(token, for: key)
        pending[key] = nil
        if case .display(let id) = key { clearPlannedOptions(for: id) }
        advanceDisplayQueue()
        message = key == .overview ? "VisionDesk could not open. Try opening the overview again."
                                   : "This screen could not open. Choose it again to retry."
    }

    /// Returns false for a duplicate scene; the bridge closes only that duplicate instance.
    @discardableResult
    func register(_ key: Key, owner: UUID, sessionID: String, openingToken: UUID? = nil) -> Bool {
        guard !closingSessions.contains(sessionID), !rejectedSessionIDs.contains(sessionID) else { return false }
        let cancelledRequest = openingToken.map { isCancelledToken($0, for: key) } == true
        let isDragOpening = openingToken.map { dragOpeningTokens[key]?.tokens.contains($0) == true } == true
        let wrongOpening: Bool
        if case .display = key, let current = pending[key], !isDragOpening {
            // An untagged restored scene remains valid on cold launch, but it cannot
            // consume a newer explicitly requested window's reservation. SwiftUI can
            // build a restored value before delivering its activity: wait for that
            // token rather than destroying the native scene during its first render.
            guard let openingToken else { return false }
            wrongOpening = openingToken != current.token
        } else { wrongOpening = false }
        if let existing = entries[key], existing.sessionID == sessionID, existing.owner == owner,
           !cancelledDisplayOpenings.contains(key), cancelledRequest || wrongOpening {
            // UIKit can route a delayed activity into the legitimate live scene. Reject
            // that activity, not its existing owner, and retain the accepted identity.
            // Close All still rejects the scene itself through its key cancellation.
            return true
        }
        guard !cancelledDisplayOpenings.contains(key), !cancelledRequest, !wrongOpening else {
            rejectedSessionIDs.insert(sessionID)
            destroy(sessionID)
            return false
        }
        if isDragOpening, let openingToken {
            dragOpeningTokens[key]?.remove(openingToken)
            if dragOpeningTokens[key]?.isEmpty == true {
                dragOpeningTokens[key] = nil
                dragOpeningKeyOrder.removeAll { $0 == key }
            }
        }
        if let existing = entries[key], existing.sessionID == sessionID, existing.owner == owner {
            if let openingToken { acceptedOpeningTokens[sessionID] = openingToken }
            return true
        }
        if let existing = entries[key], existing.sessionID != sessionID {
            rejectedSessionIDs.insert(sessionID)
            destroy(sessionID)
            if !closingSessions.contains(existing.sessionID) { activate(existing.sessionID) }
            return false
        }
        if isDragOpening, let previous = pending[key], previous.token != openingToken {
            recordCancelledToken(previous.token, for: key)
        }
        pending[key] = nil
        if let openingToken { acceptedOpeningTokens[sessionID] = openingToken }
        entries[key] = Entry(owner: owner, sessionID: sessionID)
        recordOpenOrder(key)
        if !displayQueue.isEmpty {
            Task { @MainActor [weak self] in self?.advanceDisplayQueue() }
        }
        return true
    }

    func attach(_ key: Key, owner: UUID, session: UISceneSession, openingToken: UUID? = nil) {
        sessions[session.persistentIdentifier] = session
        register(key, owner: owner, sessionID: session.persistentIdentifier, openingToken: openingToken)
    }

    func unregister(_ key: Key, owner: UUID) {
        guard let entry = entries[key], entry.owner == owner else { return }
        entries[key] = nil
        removeFromOpenOrder(key)
        sessions[entry.sessionID] = nil
    }

    func releaseSession(_ id: String) {
        guard !entries.values.contains(where: { $0.sessionID == id }) else { return }
        sessions[id] = nil
    }

    func close(_ key: Key) {
        guard let entry = entries[key], closingSessions.insert(entry.sessionID).inserted else { return }
        if case .display(let id) = key { clearPlannedOptions(for: id) }
        destroy(entry.sessionID)
        // Keep the reservation until UIKit actually removes the view; a second tap while
        // the close is in flight must not create a replacement behind the closing scene.
    }

    func closeAllDisplays() {
        cancelQueuedDisplays()
        if !plannedOptions.isEmpty { plannedOptions.removeAll() }
        if !plannedOptionsToken.isEmpty { plannedOptionsToken.removeAll() }
        // Native creation is asynchronous. Cancel pending opens too, so a late scene
        // cannot reappear after Close All without a new explicit opening intent.
        for key in pending.keys.sorted() {
            if case .display = key {
                if let opening = pending[key] { recordCancelledToken(opening.token, for: key) }
                pending[key] = nil
                cancelledDisplayOpenings.insert(key)
            }
        }
        for key in dragOpeningTokens.keys.sorted() {
            if case .display = key {
                retireDragOpenings(for: key)
                cancelledDisplayOpenings.insert(key)
            }
        }
        for key in entries.keys.sorted() {
            if case .display = key {
                cancelledDisplayOpenings.insert(key)
                if let sessionID = entries[key]?.sessionID, let token = acceptedOpeningTokens[sessionID] {
                    recordCancelledToken(token, for: key)
                }
                close(key)
            }
        }
    }
}

/// Binds the SwiftUI value window to its actual UIKit scene without changing global focus.
@MainActor
struct DeskWindowAnchor: UIViewRepresentable {
    let registry: DeskWindowRegistry
    let key: DeskWindowRegistry.Key
    var openingToken: UUID? = nil
    final class Anchor: UIView {
        let owner = UUID()
        var registry: DeskWindowRegistry?
        var key: DeskWindowRegistry.Key?
        var openingToken: UUID?
        var boundKey: DeskWindowRegistry.Key?
        weak var boundRegistry: DeskWindowRegistry?
        var sessionID: String?
        private var isDismantled = false
        private var bindingScheduled = false
        override func didMoveToWindow() {
            super.didMoveToWindow()
            bindAfterViewUpdate()
        }

        func bindAfterViewUpdate() {
            guard !isDismantled, !bindingScheduled else { return }
            bindingScheduled = true
            // Registration publishes window state. Defer it beyond SwiftUI's current update.
            Task { @MainActor [weak self] in
                guard let self, !self.isDismantled else { return }
                self.bindingScheduled = false
                let session = self.window?.windowScene?.session
                self.reconcileBinding(sessionID: session?.persistentIdentifier) {
                    guard let session, let registry = self.registry, let key = self.key else { return }
                    registry.attach(key, owner: self.owner, session: session, openingToken: self.openingToken)
                }
            }
        }

        /// Deferred callers read the current window, so a same-turn detach/reattach retains it.
        func reconcileBinding(sessionID nextSessionID: String?, attach: () -> Void) {
            guard !isDismantled else { return }
            let sameRegistry = boundRegistry === registry
            if let previous = boundKey,
               nextSessionID == nil || previous != key || sessionID != nextSessionID || !sameRegistry {
                boundRegistry?.unregister(previous, owner: owner)
                if let sessionID { boundRegistry?.releaseSession(sessionID) }
                boundKey = nil
                sessionID = nil
                boundRegistry = nil
            }
            guard let nextSessionID, let registry, let key else { return }
            sessionID = nextSessionID
            boundKey = key
            boundRegistry = registry
            attach()
        }

        func dismantleAfterViewUpdate() {
            guard !isDismantled else { return }
            isDismantled = true
            let previousRegistry = boundRegistry
            let previousKey = boundKey
            let previousSessionID = sessionID
            let previousOwner = owner
            // Detach locally now, so a previously queued binding cannot reclaim this view.
            // Registry removal publishes and must wait until SwiftUI finishes dismantling.
            registry = nil
            key = nil
            boundRegistry = nil
            boundKey = nil
            sessionID = nil
            guard let previousRegistry, let previousKey else { return }
            Task { @MainActor in
                previousRegistry.unregister(previousKey, owner: previousOwner)
                if let previousSessionID { previousRegistry.releaseSession(previousSessionID) }
            }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.registry = registry
        view.key = key
        view.openingToken = openingToken
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) {
        view.registry = registry
        view.key = key
        view.openingToken = openingToken
        view.bindAfterViewUpdate()
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.dismantleAfterViewUpdate()
    }
}
