import AppKit
import CoreGraphics
import Foundation
import IOKit

/// Non-secret preferences. The pairing credential is stored separately in Keychain.
struct RemoteHostConfiguration: Equatable {
    var enabled: Bool
    var address: String
    var allowControl: Bool
    var keepAwake: Bool
    var ownerPaused = false
    var peerPaused = false
    /// Stop Sharing must survive an app relaunch without discarding the VPN setup.
    var sharingPaused = false
    /// A failed or interrupted Forget must not let a subsequent Enable reuse the old key.
    var forgetPending = false

    /// The 0.5 releases stored the same decision under this name.
    private static let legacySharingStopped = "remote.sharingStopped"

    static let disabled = Self(enabled: false, address: "", allowControl: false, keepAwake: true)

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(enabled: defaults.bool(forKey: "remote.enabled"),
             address: defaults.string(forKey: "remote.address") ?? "",
             allowControl: defaults.bool(forKey: "remote.allowControl"),
             keepAwake: defaults.object(forKey: "remote.keepAwake") as? Bool ?? true,
             ownerPaused: defaults.bool(forKey: "remote.ownerPaused"),
             peerPaused: defaults.bool(forKey: "remote.peerPaused"),
             sharingPaused: defaults.bool(forKey: "remote.sharingPaused") || defaults.bool(forKey: legacySharingStopped),
             forgetPending: defaults.bool(forKey: "remote.forgetPending"))
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: "remote.enabled")
        defaults.set(address, forKey: "remote.address")
        defaults.set(allowControl, forKey: "remote.allowControl")
        defaults.set(keepAwake, forKey: "remote.keepAwake")
        defaults.set(ownerPaused, forKey: "remote.ownerPaused")
        defaults.set(peerPaused, forKey: "remote.peerPaused")
        defaults.set(sharingPaused, forKey: "remote.sharingPaused")
        defaults.removeObject(forKey: Self.legacySharingStopped)
        defaults.set(forgetPending, forKey: "remote.forgetPending")
    }
}

// MARK: - Unattended availability
//
// The types below decide how an unattended remote workstation stays reachable. They sit beside
// the preferences they serve, and each is pure or injectable, so the behavior harness can
// exercise every decision without sleeping, locking or capturing anything on this Mac.

/// The idle-sleep hold a remote workstation keeps while it is shared, and while it is
/// recovering so that it can be shared again.
///
/// Releasing the hold is not neutral on an unattended Mac. Its user idle time keeps growing
/// while the hold prevents sleep, so when the hold is released the idle timers are usually
/// already past their settings and macOS can put the display to sleep at once. A sleeping
/// display pauses sharing (`screensDidSleepNotification`), and nothing remote can wake it. So a
/// stop that only rebuilds capture keeps the hold, and a stop that ends sharing — the owner's,
/// a lock, a sleep, a terminal failure — gives it up.
final class KeepAwakeHold {
    private let begin: () -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private var activity: NSObjectProtocol?

    var isHeld: Bool { activity != nil }

    /// Defaults to the real process activity. Checks inject a recorder instead, so running them
    /// never creates a power assertion on the Mac.
    init(begin: @escaping () -> NSObjectProtocol = {
            ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                                                  reason: "Keep your remote VisionDesk workstation available")
         },
         end: @escaping (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }) {
        self.begin = begin
        self.end = end
    }

    /// Idempotent: an existing hold is kept, never stacked.
    func hold() {
        guard activity == nil else { return }
        activity = begin()
    }

    /// Idempotent, and safe to call from `deinit`.
    func release() {
        guard let current = activity else { return }
        activity = nil
        end(current)
    }
}

/// How long an unattended remote host waits before starting sharing again, and how long it may
/// keep the Mac awake while those starts keep failing.
///
/// The schedule itself is unchanged: 1 second for a resume with no failure behind it (wake,
/// unlock, a display change), then 2, 4, 8, 16 and at most 30 seconds after failures. What
/// changed is when it starts over. Every successful start used to reset it, so a capture that
/// came up and failed again seconds later restarted every two seconds indefinitely — and each
/// restart stops the listener, which disconnects the headset. Now only a session that stays up
/// for `stableSessionSeconds` counts as recovered, and one that keeps failing sooner backs off.
///
/// Keeping the Mac awake through a restart is what lets an unattended host come back. Keeping it
/// awake through a failure that never clears held the Mac and every display awake indefinitely
/// while nothing was shared. So the hold lasts `keepAwakeLimitSeconds` from the first failure of
/// a run. Ten minutes covers the whole ramp plus about twenty attempts at the 30-second ceiling,
/// longer than the transient causes take to clear: the capture service restarting, a display
/// rearranging, the login keychain unlocking, the network re-routing. Past it the hold is
/// released and the Mac follows its own energy settings, which VisionDesk never changes, while
/// restarts continue at the ceiling until one succeeds, the session pauses the host, or the owner
/// stops it.
struct RemoteRecoveryBackoff: Equatable {
    static let maximumAttempt = 5
    static let maximumDelaySeconds = 30
    static let stableSessionSeconds: TimeInterval = 60
    static let keepAwakeLimitSeconds: TimeInterval = 10 * 60

    private(set) var attempt = 0
    /// Uptime of the first failure since the host last shared stably or was paused on purpose.
    private(set) var failingSince: TimeInterval?

    var delaySeconds: Int { min(Self.maximumDelaySeconds, 1 << min(attempt, Self.maximumAttempt)) }

    mutating func recordFailure(at uptime: TimeInterval) {
        attempt = min(attempt + 1, Self.maximumAttempt)
        if failingSince == nil { failingSince = uptime }
    }

    /// Called once a session has stayed up long enough, and when sharing is suspended on
    /// purpose, so the resume that follows is prompt and a later failure gets a full window.
    mutating func reset() {
        attempt = 0
        failingSince = nil
    }

    /// Whether a restart scheduled at `uptime` may keep the Mac awake while it waits.
    func keepsAwake(at uptime: TimeInterval) -> Bool {
        guard let failingSince else { return true }
        return uptime - failingSince < Self.keepAwakeLimitSeconds
    }

    static func isStable(sharingFor duration: TimeInterval) -> Bool { duration >= stableSessionSeconds }

    /// A failure explanation followed by when the next automatic attempt happens, so the owner
    /// can tell a host that is recovering from one that has given up — and, past the window,
    /// that it no longer keeps the Mac awake meanwhile.
    static func status(_ reason: String, retryingIn seconds: Int, keepingAwake: Bool = true) -> String {
        let retry = "Retrying in \(seconds) s."
        let note = keepingAwake ? retry : "\(retry) This Mac is no longer kept awake while it retries."
        let sentence = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = sentence.last else { return note }
        return ".!?)".contains(last) ? "\(sentence) \(note)" : "\(sentence). \(note)"
    }
}

/// What macOS reports about the console session right now. Read directly, never cached.
struct HostSessionObservation: Equatable {
    private enum ScreenLockState: Equatable { case unlocked, locked, unknown }

    var onConsole: Bool
    private var screenLockState: ScreenLockState
    var displaysAsleep: Bool

    /// Unknown is deliberately exposed as locked so every authorization consumer fails closed.
    var screenLocked: Bool {
        get { screenLockState != .unlocked }
        set { screenLockState = newValue ? .locked : .unlocked }
    }

    init(onConsole: Bool, screenLocked: Bool?, displaysAsleep: Bool) {
        self.onConsole = onConsole
        screenLockState = screenLocked.map { $0 ? .locked : .unlocked } ?? .unknown
        self.displaysAsleep = displaysAsleep
    }

    /// The session is this Mac's to share only when every live signal is affirmatively available.
    var isAvailable: Bool { onConsole && screenLockState == .unlocked && !displaysAsleep }

    static func current() -> HostSessionObservation {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return HostSessionObservation(
            onConsole: session?[kCGSessionOnConsoleKey as String] as? Bool == true,
            screenLocked: combinedLockState(session: session?["CGSSessionScreenIsLocked"] as? Bool, console: consoleLockState()),
            displaysAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0
        )
    }
    // The session dictionary may omit its lock key on an unlocked Mac.
    // Any affirmative lock wins. Missing evidence from both sources denies sharing.
    static func combinedLockState(session: Bool?, console: Bool?) -> Bool? {
        if session == true || console == true { return true }
        return session ?? console
    }

    private static func consoleLockState() -> Bool? {
        let entry = IORegistryGetRootEntry(kIOMainPortDefault)
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let flag = IORegistryEntryCreateCFProperty(
            entry, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue(), CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
        return flag as? Bool
    }

}

/// A session notification, reduced to what it means for remote sharing.
enum HostSessionNotice: CaseIterable, Hashable {
    case locked, unlocked, willSleep, didWake, screensSlept, screensWoke, sessionResigned, sessionActivated

    /// A lock, a system or display sleep and a session switch pause sharing; their answers resume it.
    var pausesSharing: Bool {
        switch self {
        case .locked, .willSleep, .screensSlept, .sessionResigned: return true
        case .unlocked, .didWake, .screensWoke, .sessionActivated: return false
        }
    }
}

/// Session conditions learned from notifications and unavailable live observations.
///
/// An unavailable condition is latched until its corresponding affirmative notification arrives.
/// A stale or unknown live reading may therefore pause sharing, but can never clear a pause and
/// silently restore pixels or control after the owner leaves the console session.
struct HostSessionFlags: Equatable {
    /// Covers at least one `CompanionModel.selfHealInterval` (15 s) plus scheduling slack so a
    /// recovery notice arriving ahead of the OS state update can still confirm, while expiring
    /// stale unconfirmed tokens.
    static let confirmationWindowSeconds: TimeInterval = 20
    private var confirming: [HostSessionNotice: TimeInterval] = [:]
    var locked = false
    var sessionInactive = false
    var screensAsleep = false
    var sleeping = false
    var blocksResume: Bool { locked || sleeping || sessionInactive || screensAsleep }

    mutating func apply(_ notice: HostSessionNotice, at now: TimeInterval) {
        switch notice {
        case .locked: confirming.removeValue(forKey: .unlocked); locked = true
        case .unlocked: confirming[.unlocked] = now; locked = false
        case .willSleep: sleeping = true
        case .didWake: sleeping = false
        case .screensSlept: confirming.removeValue(forKey: .screensWoke); screensAsleep = true
        case .screensWoke: confirming[.screensWoke] = now; screensAsleep = false
        case .sessionResigned: confirming.removeValue(forKey: .sessionActivated); sessionInactive = true
        case .sessionActivated: confirming[.sessionActivated] = now; sessionInactive = false
        }
    }

    /// Live state can revoke availability but cannot manufacture an affirmative resume signal.
    mutating func apply(_ live: HostSessionObservation, at now: TimeInterval? = nil) {
        if let now {
            confirming = confirming.filter { now - $0.value >= 0 && now - $0.value < Self.confirmationWindowSeconds }
        }
        // A recovery notice can precede the corresponding OS value change.
        // Keep its permission to clear only that latch, consuming it on confirmation.
        if !live.screenLocked && confirming.removeValue(forKey: .unlocked) != nil { locked = false }
        if live.onConsole && confirming.removeValue(forKey: .sessionActivated) != nil { sessionInactive = false }
        if !live.displaysAsleep && confirming.removeValue(forKey: .screensWoke) != nil { screensAsleep = false }
        locked = locked || live.screenLocked
        sessionInactive = sessionInactive || !live.onConsole
        screensAsleep = screensAsleep || live.displaysAsleep
    }
}

/// The macOS notifications a host acts on, delivered on the main actor until this is released:
/// sleep, wake and user switches from the workspace, locking from the distributed center, and
/// display rearrangements from the app's own center.
final class HostNotificationObserver {
    private var observations: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    init(session: @escaping @MainActor (HostSessionNotice) -> Void, displaysChanged: @escaping @MainActor () -> Void) {
        let workspace = NSWorkspace.shared.notificationCenter
        let workspaceNotices: [(Notification.Name, HostSessionNotice)] = [
            (NSWorkspace.willSleepNotification, .willSleep), (NSWorkspace.didWakeNotification, .didWake),
            (NSWorkspace.screensDidSleepNotification, .screensSlept), (NSWorkspace.screensDidWakeNotification, .screensWoke),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionResigned),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionActivated)
        ]
        for (name, notice) in workspaceNotices { observe(workspace, name) { session(notice) } }
        for (name, notice) in [("com.apple.screenIsLocked", HostSessionNotice.locked), ("com.apple.screenIsUnlocked", .unlocked)] {
            observe(DistributedNotificationCenter.default(), NSNotification.Name(name)) { session(notice) }
        }
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, displaysChanged)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
        observations.append((center, token))
    }

    deinit {
        for observation in observations { observation.center.removeObserver(observation.token) }
    }
}

// MARK: - Companion window
//
// A remote workstation keeps hosting with its window closed, so the menu bar item, a Dock click
// and a second launch are how the owner gets the window back. This sits with the host types,
// outside the SwiftUI scene, so the behavior harness can exercise it.

/// Shows the one companion window and keeps the window's comings and goings away from sharing.
///
/// The scene is a single `Window` with a stable identity, so opening it raises the window that is
/// already there, or recreates it if it was closed, and never adds a second. Launch-only work —
/// starting the configured remote host — runs the first time the window appears: closing and
/// reopening it later neither restarts sharing the owner stopped nor touches input or hosting.
///
/// Every method runs on the main actor. The type itself is not isolated, so the app delegate can
/// create it as a stored property.
final class CompanionWindowLifecycle {
    static let sceneID = "companion"

    private let activate: @MainActor () -> Void
    /// SwiftUI's action for opening the scene. Only views receive it, so the window and the menu
    /// bar item pass it on, and a Dock click or relaunch, which has no view, uses the latest one.
    private var openScene: (@MainActor () -> Void)?
    private var launched = false

    init(activate: @escaping @MainActor () -> Void = { NSApp.activate() }) {
        self.activate = activate
    }

    @MainActor
    func register(openScene: @escaping @MainActor () -> Void) { self.openScene = openScene }

    /// Brings the companion window to the front with the app active. False until a view has
    /// supplied the action.
    @MainActor @discardableResult
    func show() -> Bool {
        guard let openScene else { return false }
        activate()
        openScene()
        return true
    }

    /// Answers `applicationShouldHandleReopen`. Once the window has been shown here, AppKit is told
    /// the reopen is handled and adds nothing; before any view has appeared, its default runs.
    @MainActor
    func shouldHandleReopen() -> Bool { !show() }

    /// Called whenever the window appears. Starts the configured host the first time only, and
    /// returns whether this was that first time.
    @MainActor
    func windowAppeared(_ model: CompanionModel, arguments: [String] = CommandLine.arguments) -> Bool {
        guard !launched else { return false }
        launched = true
        // Launch arguments cannot grant capture or control consent. Isolated diagnostic
        // modes never auto-start saved hosting; otherwise only already-saved hosting starts here.
        let isolated = arguments.contains("--capture-check")
            || arguments.contains("--input-latency-check")
            || arguments.contains("--pairing-store-check")
        if !isolated { model.startSavedHosting() }
        return true
    }

    /// Closing the window ends the key reveal. Both listener modes stay in the menu bar.
    @MainActor
    func windowClosed(_ model: CompanionModel) {
        model.hidePairingKey()
    }
}
