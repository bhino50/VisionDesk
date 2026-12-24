import AppKit
import Security
import Combine
import ScreenCaptureKit
import DeskCore
import DeskTransport

@MainActor
final class CompanionModel: ObservableObject {
    let virtualDisplays = VirtualDisplayManager()
    @Published var displays: [DisplayInfo] = []
    @Published private(set) var availableDisplays: [DisplayInfo] = []
    @Published var selectedDisplayIDs: Set<UInt32>?
    @Published private(set) var displayQuality: DisplayQuality
    private let saveDisplayQuality: (DisplayQuality) -> Void
    @Published private(set) var targetFrameRate: TargetFrameRate
    private let saveTargetFrameRate: (TargetFrameRate) -> Void
    @Published private(set) var allowClipboard: Bool
    private let saveAllowClipboard: (Bool) -> Void
    private let readClipboard: () -> String?
    private let writeClipboard: (String) -> Void
    let saveDisplaySelection: (Set<UInt32>?) -> Void
    let resolveDisplaySelection: (([DisplayInfo]) -> Set<UInt32>?)?
    let displayIdentityProvider: ((UInt32) -> String?)?
    @Published private var sessionStatus: String?
    var status: String {
        get {
            if let sessionStatus { return sessionStatus }
            if displays.isEmpty {
                return availableDisplays.isEmpty ? "Connect or wake a screen to start sharing."
                                                : "Choose a screen under Displays to start sharing."
            }
            guard screenPermission else { return "Allow Screen Recording so VisionDesk can share your selected screens." }
            return "Choose Start Sharing to make this Mac available on Vision Pro."
        }
        set { sessionStatus = newValue }
    }
    @Published var pairingKey = ""
    @Published var sharing = false
    @Published var busy = false
    @Published var connected = false
    @Published var controlEnabled = false
    @Published var testMode = false {
        didSet {
            guard oldValue != testMode else { return }
            // Do not replace a pre-existing Stop when entering diagnostics. An
            // active real grant must be suspended, and leaving diagnostics always
            // requires a deliberate real-input grant at the Mac.
            let armed = sessionRequestedControl && !ownerPausedControl && !peerPausedControl
            revoke("Input mode changed. Enable it again on this Mac.",
                   ownerPause: !testMode || controlEnabled || autoEnablePending || armed)
        }
    }
    /// True while an automatic restart is scheduled, so the owner can always stop it.
    @Published private(set) var restartPending = false
    // Diagnostic counters must not redraw the companion and menu bar for every input or frame.
    // Values update immediately; the watchdog publishes their UI refresh at most four times/sec.
    var inputCount = 0 { didSet { statisticsDirty = true } }
    var lastInput = "No input received" { didSet { statisticsDirty = true } }
    var framesSent = 0 { didSet { statisticsDirty = true } }
    var framesDropped = 0 { didSet { statisticsDirty = true } }
    // Read directly by the diagnostics that report them. No view shows them, so they never ask
    // for a redraw: encoders keep running while no headset is attached, and marking these dirty
    // redrew the idle companion four times a second for as long as it was left sharing.
    private(set) var encodedFrameCounts: [UInt32: Int] = [:]
    private(set) var encodedByteCount = 0
    var videoEncoderCount: Int { captures.filter(\.isEncodingVideo).count }
    var sendingH264: Bool { peerUsesVideo }
    private(set) var videoReceipts = 0
    private(set) var decodeRoundTripMS: Double?
    var feedbackEnabled: Bool { peerSupportsFrameFeedback && peerUsesVideo }
    var singleMessageClicks: Bool { peerSupportsAtomicClicks && connected }
    /// Whether a headset session is attached, which decides whether anyone but this companion
    /// is looking at the JPEG output.
    var isHeadsetAttached: Bool { channel != nil }
    /// The JPEG spacing the captures are currently told to use.
    var imageInterval: TimeInterval {
        DisplayCapture.previewInterval(isDeliveringVideo: peerUsesVideo, isHeadsetAttached: isHeadsetAttached, isVideoCapture: true)
    }
    /// An unattended host that will start sharing by itself — when a pause ends, once the display
    /// arrangement allows, or through the self-heal check — though no restart is scheduled yet.
    /// Every change to its inputs also publishes `status`, `busy` or `sharing`, so views stay current.
    var autoRecoveryArmed: Bool {
        persistentHostingRequested && remoteHostingRequested && !manuallyStopped && !sharing && !busy
    }
    /// Whether Stop Sharing has something to stop: a session, its preparation, a scheduled
    /// restart, or an armed automatic one.
    var canStopSharing: Bool { sharing || busy || restartPending || autoRecoveryArmed }

    var connectionTitle: String {
        if connected { return "Vision Pro connected" }
        if sharing { return "Ready to connect" }
        if busy { return "Preparing screens" }
        if restartPending { return "Retry scheduled" }
        if autoRecoveryArmed { return "Sharing paused" }
        return manuallyStopped ? "Sharing stopped" : "Connect your Vision Pro"
    }

    var connectionSubtitle: String {
        if connected {
            let count = displays.count
            let screens = count == 1 ? "1 screen" : "\(count) screens"
            return remoteConfiguration.enabled ? "Sharing \(screens) by address."
                                               : "Sharing \(screens) on your local network."
        }
        if sharing {
            return remoteConfiguration.enabled ? "On Vision Pro, choose Connect by Address in VisionDesk."
                                               : "On Vision Pro, select this Mac in Nearby Macs."
        }
        return "Choose which screens to share and whether to allow control."
    }

    /// Fires for every image a capture delivers, idle repeats included, so a diagnostic can
    /// confirm capture is alive independently of the companion UI.
    let imageDelivered = PassthroughSubject<UInt32, Never>()
    @Published var screenPermission = false
    @Published var inputPermission = false
    @Published private(set) var remoteConfiguration: RemoteHostConfiguration
    /// The answer to the owner's last action in the remote access panel, shown beside it.
    @Published var lanConfiguration: LANHostConfiguration
    let loadLANKey: () throws -> PairingKey?
    let deleteLANKey: () throws -> Void
    let saveLANKey: (PairingKey) throws -> Void
    let saveLANConfiguration: (LANHostConfiguration) -> Void
    /// Set only after the remembered-key listener starts; cleared on every teardown.
    var listenerKeepsPairing = false
    @Published var remoteFeedback: RemoteFeedback?
    /// When the remembered key on screen hides itself. Nil unless the owner asked to see that key.
    @Published private(set) var pairingKeyHidesAt: Date?
    /// The last status this Mac addressed to a connected headset, for diagnostics. Never the key.
    private(set) var lastHeadsetNotice: String?
    /// The last status message addressed to a connected headset, for correlated-stop diagnostics.
    private(set) var lastHeadsetStatus: DeskMessage?
    // What remote access reads and writes outside this process. Injected so the checks never read
    // this Mac's interfaces, Keychain, preferences or permission grants.
    let localAddresses: () -> [String]
    let loadRemoteKey: () throws -> PairingKey?
    let saveRemoteKey: (PairingKey) throws -> Void
    let deleteRemoteKey: () throws -> Void
    let saveRemoteConfiguration: (RemoteHostConfiguration) -> Void
    let screenCaptureAccess: () -> Bool
    let keyReveal: PairingKeyReveal
    private var autoEnablePending = false
    private var statisticsDirty = false
    private var lastIdlePermissionProbe = -Double.infinity
    private var sessionRequestedControl = false
    var ownerPausedControl = false
    var peerPausedControl = false
    /// Whether compressed video is actually going to the peer. Every capture is told, because
    /// that — not the presence of an encoder — is what sets each display's JPEG cadence: during
    /// negotiation the encoders are already running while the headset is still being served
    /// images, and throttling on encoder existence would hold that window at two frames/sec.
    private var videoSendRecovery = VideoSendRecovery()
    /// Internal so the behavior harness can exercise delivery without a real capture.
    var peerUsesVideo = false {
        didSet {
            guard oldValue != peerUsesVideo else { return }
            videoSendRecovery = VideoSendRecovery()
            if peerUsesVideo { videoSendRecovery.requireKeyframes(for: displays.map(\.id)) }
            captures.forEach { $0.setDeliveringVideo(peerUsesVideo) }
        }
    }
    private var peerSupportsWindowPacing = false
    private var displayDemand = DisplayDemand()
    private var peerSupportsAtomicClicks = false
    private var peerSupportsFrameFeedback = false
    private var peerSupportsVideo = false {
        didSet {
            if !peerSupportsVideo {
                peerSupportsFrameFeedback = false
                peerSupportsWindowPacing = false
                displayDemand = DisplayDemand()
                updateCaptureRates()
                peerSupportsAtomicClicks = false
                videoReceipts = 0
                decodeRoundTripMS = nil
            }
        }
    }
    private(set) var lastKeyframeRequest: [UInt32: TimeInterval] = [:]
    let keepAwake: KeepAwakeHold
    var resumeTask: Task<Void, Never>? {
        didSet { if restartPending != (resumeTask != nil) { restartPending = resumeTask != nil } }
    }
    var remoteSuspended = false
    var hostSession = HostSessionFlags()
    var backoff = RemoteRecoveryBackoff()
    private var sharingStartedUptime: TimeInterval?
    /// Set once remote hosting has been asked for, so the self-heal backstop never starts a host
    /// nobody started. A manual stop withdraws it through `manuallyStopped`.
    var remoteHostingRequested = false
    var lastSelfHealUptime = -Double.infinity
    private var keyHideTask: Task<Void, Never>?
    private let captureLifecycle = CaptureLifecycle()
    /// Captures whose native start is still under way, so a stop can silence them at once.
    private var preparingCaptures: [DisplayCapture] = []
    private var appLaunchTimeoutTask: Task<Void, Never>?
    private(set) var videoUnavailableGeneration: Int?
    private var videoUnavailableReason = ""
    var manuallyStopped = false
    private let server = DeskServer()
    let dockAppLauncher: DockAppLauncher
    private var keyboardReceipts: [UUID: String] = [:]
    private var keyboardReceiptOrder: [UUID] = []
    private var peerSupportsKeyboardFocus = false
    private let keyboardFocusProbe = SystemKeyboardFocusProbe()
    private lazy var keyboardFocusMonitor = KeyboardFocusMonitor(
        provider: { [keyboardFocusProbe] in await keyboardFocusProbe.read() },
        emit: { [weak self] message in
            guard let self, self.peerSupportsKeyboardFocus, self.connected, self.requireAvailableHostSession(suspendActive: false) else { return }
            if message.textInputFocused == true {
                guard self.controlEnabled, !self.testMode, self.input.hasPermission,
                      ProcessInfo.processInfo.systemUptime - self.lastHeartbeat < 1.5,
                      self.displays.contains(where: { $0.id == message.displayID }) else { return }
            }
            self.channel?.send(message)
        })
    private var peerSupportsExtendedKeyboardKeys = false
    private var peerSupportsKeyboardAcknowledgements = false
    /// Internal so the behavior harness can exercise correlated stop replies without opening a socket.
    var peerSupportsStopAcknowledgements = false
    /// Internal so the behavior harness can exercise clipboard and system-shortcut gating without opening a socket.
    var peerSupportsClipboardSync = false
    var peerOfferedClipboardSync = false
    var peerSupportsSystemShortcutKeys = false
    private var peerSupportsDockLauncher = false
    private var appLaunchInFlight: Bool { appLaunchToken != nil }
    private var appLaunchToken: UUID?
    private var lastAppLaunch = -Double.infinity
    private var lastAppCatalog = -Double.infinity
    private var advertisedDockApps: [DockAppInfo] = []
    private let input: InputOutput
    /// The authenticated session. Captures follow it, because whether anyone is attached decides
    /// how often their JPEG has to be encoded.
    private var channel: DeskConnection? {
        didSet {
            guard (oldValue == nil) != (channel == nil) else { return }
            let attached = channel != nil
            captures.forEach { $0.setHeadsetAttached(attached) }
        }
    }
    private var captures: [DisplayCapture] = []
    /// JPEG sent on attach and on fallback. No companion view displays the screen contents.
    private(set) var latestFrames: [UInt32: Data] = [:]
    /// The inventory the current session was built from, before ScreenCaptureKit narrowed it.
    /// Nil whenever nothing is being shared, which a display notification treats as changed.
    var sessionInventory: [DisplayInfo]? {
        didSet { sessionPixelWidths = sessionInventory.map(pixelWidths) ?? [:] }
    }
    /// `DisplayInfo` is unchanged when a display only switches between 1x and Retina.
    private(set) var sessionPixelWidths: [UInt32: Int] = [:]
    private let backingPixelWidth: @MainActor (DisplayInfo) -> Int
    private var lastHeartbeat = -Double.infinity
    private var rateStart = ProcessInfo.processInfo.systemUptime
    private var rateCount = 0
    var generation = 0
    private var timer: Timer?
    private var notifications: HostNotificationObserver?
    private let contentProvider: () async throws -> SCShareableContent
    let inventoryProvider: @MainActor () -> [DisplayInfo]
    let liveSession: () -> HostSessionObservation
    /// Awake uptime for the unattended-availability decisions: notice precedence, self-heal
    /// pacing and the recovery keep-awake window. Injected so the harness can step through them.
    let uptime: () -> TimeInterval

    /// How often an idle remote host that should be sharing re-checks the live session.
    static let selfHealInterval: TimeInterval = 15
    /// What a pause says. Only these give way to the display limit again; see `resumeRemote`.
    static let pausedStatus = "Remote sharing paused. It resumes when this Mac is awake and unlocked."
    static let pausedUntilUnlockedStatus = "Remote sharing is paused until this Mac is unlocked."

    init(selectedDisplayIDs: Set<UInt32>? = nil,
         displayQuality: DisplayQuality = .automatic,
         saveDisplayQuality: @escaping (DisplayQuality) -> Void = { _ in },
         targetFrameRate: TargetFrameRate = .auto,
         saveTargetFrameRate: @escaping (TargetFrameRate) -> Void = { _ in },
         saveDisplaySelection: @escaping (Set<UInt32>?) -> Void = { _ in },
         resolveDisplaySelection: (([DisplayInfo]) -> Set<UInt32>?)? = nil,
         displayIdentity: ((UInt32) -> String?)? = nil,
         lanConfiguration: LANHostConfiguration = .disabled,
         loadLANKey: @escaping () throws -> PairingKey? = LANHostKeychain.load,
         saveLANKey: @escaping (PairingKey) throws -> Void = LANHostKeychain.save,
         deleteLANKey: @escaping () throws -> Void = LANHostKeychain.delete,
         saveLANConfiguration: @escaping (LANHostConfiguration) -> Void = { $0.save() },
         remoteConfiguration: RemoteHostConfiguration = .disabled,
         localAddresses: @escaping () -> [String] = LocalNetworkAddresses.all,
         loadRemoteKey: @escaping () throws -> PairingKey? = RemoteHostKeychain.load,
         saveRemoteKey: @escaping (PairingKey) throws -> Void = RemoteHostKeychain.save,
         deleteRemoteKey: @escaping () throws -> Void = RemoteHostKeychain.delete,
         saveRemoteConfiguration: @escaping (RemoteHostConfiguration) -> Void = { $0.save() },
         contentProvider: @escaping () async throws -> SCShareableContent = {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    },
         inventory: @escaping @MainActor () -> [DisplayInfo] = CompanionModel.liveInventory,
         backingPixelWidth: @escaping @MainActor (DisplayInfo) -> Int = {
        DisplayCapture.backingPixelWidth(for: $0.id, logicalWidth: Int($0.pointWidth))
    },
         liveSession: @escaping () -> HostSessionObservation = HostSessionObservation.current,
         keepAwake: KeepAwakeHold = KeepAwakeHold(),
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         screenCaptureAccess: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
         controlAccess: InputPermissionCache = InputPermissionCache(),
         keyReveal: PairingKeyReveal = .standard,
         dockAppLauncher: DockAppLauncher? = nil,
         allowClipboard: Bool = false,
         saveAllowClipboard: @escaping (Bool) -> Void = { _ in },
         readClipboard: @escaping () -> String? = { NSPasteboard.general.string(forType: .string) },
         writeClipboard: @escaping (String) -> Void = { text in
             let pasteboard = NSPasteboard.general
             _ = pasteboard.clearContents()
             _ = pasteboard.setString(text, forType: .string)
         }) {
        self.dockAppLauncher = dockAppLauncher ?? DockAppLauncher()
        self.selectedDisplayIDs = selectedDisplayIDs
        self.displayQuality = displayQuality
        self.saveDisplayQuality = saveDisplayQuality
        self.targetFrameRate = targetFrameRate
        self.saveTargetFrameRate = saveTargetFrameRate
        self.allowClipboard = allowClipboard
        self.saveAllowClipboard = saveAllowClipboard
        self.readClipboard = readClipboard
        self.writeClipboard = writeClipboard
        self.saveDisplaySelection = saveDisplaySelection
        self.resolveDisplaySelection = resolveDisplaySelection
        self.displayIdentityProvider = displayIdentity
        self.lanConfiguration = lanConfiguration
        self.loadLANKey = loadLANKey
        self.saveLANKey = saveLANKey
        self.deleteLANKey = deleteLANKey
        self.saveLANConfiguration = saveLANConfiguration
        ownerPausedControl = remoteConfiguration.enabled ? remoteConfiguration.ownerPaused : lanConfiguration.ownerPaused
        peerPausedControl = remoteConfiguration.enabled ? remoteConfiguration.peerPaused : lanConfiguration.peerPaused
        self.localAddresses = localAddresses
        self.loadRemoteKey = loadRemoteKey
        self.saveRemoteKey = saveRemoteKey
        self.deleteRemoteKey = deleteRemoteKey
        self.saveRemoteConfiguration = saveRemoteConfiguration
        self.contentProvider = contentProvider
        self.inventoryProvider = inventory
        self.backingPixelWidth = backingPixelWidth
        self.liveSession = liveSession
        self.keepAwake = keepAwake
        self.uptime = uptime
        self.screenCaptureAccess = screenCaptureAccess
        self.keyReveal = keyReveal
        self.remoteConfiguration = remoteConfiguration
        input = InputOutput(permission: controlAccess)
        hostSession.apply(liveSession(), at: self.uptime())
        inputPermission = input.hasPermission
        timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchdog() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        notifications = HostNotificationObserver(session: { [weak self] notice in self?.receiveSessionNotice(notice) },
                                                 displaysChanged: { [weak self] in self?.displayConfigurationChanged() })
        refreshInventory()
    }

    func refreshInventory() {
        let inventory = inventoryProvider()
        if inventory != availableDisplays { availableDisplays = inventory }
        if let resolveDisplaySelection {
            let resolved = resolveDisplaySelection(inventory)
            if resolved != selectedDisplayIDs { selectedDisplayIDs = resolved }
        }
        let selected = DisplayCapturePlan.select(inventory: inventory, preferredIDs: selectedDisplayIDs)
        if selected != displays { displays = selected }
        // Assigning an unchanged value still publishes, which redraws the whole companion, and
        // the setup panel calls this every two seconds while sharing is stopped.
        let screenAllowed = screenCaptureAccess()
        if screenAllowed != screenPermission { screenPermission = screenAllowed }
        refreshControlPermission()
    }

    /// Reads Accessibility access now. Publishes only a change, for the reason above.
    @discardableResult
    func refreshControlPermission() -> Bool {
        let allowed = input.hasPermission
        if allowed != inputPermission { inputPermission = allowed }
        // Release a held drag and update both ends even when no further input arrives.
        if !allowed, controlEnabled, !testMode { revoke(HeadsetNotice.controlNeedsAccessibility) }
        return allowed
    }

    func requestInputPermission() { input.requestPermission(); refreshControlPermission() }

    static let displayQualityPreference = "VisionDesk.displayQuality"
    static let defaultTargetFrameRateKey = "VisionDesk.targetFrameRate"
    static let allowClipboardPreference = "VisionDesk.allowClipboard"

    static func loadDisplayQuality(defaults: UserDefaults = .standard) -> DisplayQuality {
        DisplayQuality(savedValue: defaults.string(forKey: displayQualityPreference))
    }

    static func persistDisplayQuality(_ quality: DisplayQuality, defaults: UserDefaults = .standard) {
        defaults.set(quality.rawValue, forKey: displayQualityPreference)
    }

    static func loadTargetFrameRate(defaults: UserDefaults = .standard) -> TargetFrameRate {
        TargetFrameRate(savedValue: defaults.integer(forKey: defaultTargetFrameRateKey))
    }

    static func persistTargetFrameRate(_ rate: TargetFrameRate, defaults: UserDefaults = .standard) {
        defaults.set(rate.rawValue, forKey: defaultTargetFrameRateKey)
    }

    static func loadAllowClipboard(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: allowClipboardPreference)
    }

    static func persistAllowClipboard(_ allowed: Bool, defaults: UserDefaults = .standard) {
        defaults.set(allowed, forKey: allowClipboardPreference)
    }

    /// Settings never restart capture or renew sharing/control that the owner stopped.
    @discardableResult
    func setDisplayQuality(_ quality: DisplayQuality) -> Bool {
        guard !canStopSharing else { return false }
        guard displayQuality != quality else { return true }
        saveDisplayQuality(quality)
        displayQuality = quality
        return true
    }

    /// Settings never restart capture or renew sharing/control that the owner stopped.
    @discardableResult
    func setTargetFrameRate(_ rate: TargetFrameRate) -> Bool {
        guard !canStopSharing else { return false }
        guard targetFrameRate != rate else { return true }
        saveTargetFrameRate(rate)
        targetFrameRate = rate
        return true
    }

    func applyDisplayQuality(_ quality: DisplayQuality) {
        guard displayQuality != quality else { return }
        saveDisplayQuality(quality)
        displayQuality = quality
        restartIfSharing()
    }

    func applyTargetFrameRate(_ rate: TargetFrameRate) {
        guard targetFrameRate != rate else { return }
        saveTargetFrameRate(rate)
        targetFrameRate = rate
        restartIfSharing()
    }

    func setAllowClipboard(_ allowed: Bool) {
        guard allowClipboard != allowed else { return }
        saveAllowClipboard(allowed)
        allowClipboard = allowed
        if allowed, connected, peerOfferedClipboardSync, !peerSupportsClipboardSync {
            peerSupportsClipboardSync = channel?.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                                                  clipboardSync: true)) == true
        }
    }

    private func restartIfSharing() {
        guard sharing, !busy else { return }
        let hadControl = reconnectControlAllowed
        let retainAwake = remoteConfiguration.enabled && remoteConfiguration.keepAwake
        stop(manual: false, retainKeepAwake: retainAwake, headsetNotice: HeadsetNotice.restarting)
        start(allowControl: hadControl, resetControlPause: false)
    }

    func start(allowControl: Bool = false, resetControlPause: Bool = true) {
        guard !sharing, !busy else { return }
        // Only the owner's own Start can undo the owner's saved Stop.
        guard resetControlPause || !remoteConfiguration.enabled || !remoteConfiguration.sharingPaused else { return }
        if let pending = resumeTask {
            pending.cancel()
            resumeTask = nil
        }
        manuallyStopped = false
        remoteHostingRequested = true
        func clearRemoteSharingPause() {
            guard remoteConfiguration.enabled && remoteConfiguration.sharingPaused else { return }
            var configuration = remoteConfiguration
            configuration.sharingPaused = false
            adoptRemoteConfiguration(configuration)
        }
        if !remoteConfiguration.enabled { setLANAvailability(true) }
        // Explicit local starts may clear a stale session latch only when live OS state is
        // affirmatively available; unattended starts (`resetControlPause == false`) stay latched.
        if resetControlPause && hostSession.blocksResume && liveSession().isAvailable {
            hostSession = HostSessionFlags()
            remoteSuspended = false
        }
        if !requireAvailableHostSession(suspendActive: false) {
            clearRemoteSharingPause()
            // Paused exactly like a lock, so the display must not be kept awake behind it.
            keepAwake.release()
            status = Self.pausedUntilUnlockedStatus; return
        }
        refreshInventory()
        let arrangement = displays
        guard !arrangement.isEmpty else {
            clearRemoteSharingPause()
            keepAwake.release()
            status = displaySelectionUnavailableStatus
            return
        }
        // The saved address, that this Mac has it, then the key, all before capture. A cause that can
        // clear by itself — Tailscale still connecting, the login keychain still locked — retries on
        // the backoff without preparing anything; one that cannot waits for the owner.
        let remote: (endpoint: RemoteMacAddress, key: PairingKey)?
        if remoteConfiguration.enabled {
            switch checkRemoteStart() {
            case .stop(let reason): stop(); status = reason; return
            case .retry(let reason): clearRemoteSharingPause(); manuallyStopped = false; recoverRemote(after: reason); return
            case .ready(let endpoint, let key): clearRemoteSharingPause(); remote = (endpoint, key)
            }
        } else { remote = nil }
        let plan: HostListenerPlan
        do { plan = try listenerPlan(remote: remote, allowCreation: resetControlPause) }
        catch let error as PairingKeyStoreError {
            switch error {
            case .invalidAccount, .notEntitled:
                stop(); status = error.localizedDescription; return
            case .untrustedItemPolicy, .unreadableItem:
                stop(); status = "Saved pairing needs repair. Open Settings & Troubleshooting and reset pairing, then try again."; return
            case .accessDenied(let code) where code == errSecAuthFailed || code == errSecUserCanceled:
                stop(); status = error.localizedDescription; return
            default:
                recoverRemote(after: "Could not access saved pairing. Unlock Keychain, then try again."); return
            }
        }
        catch is FirstPairingSaveFailure {
            stop(); status = "Could not save the first pairing key. Unlock Keychain, then start sharing again."; return
        }
        catch { recoverRemote(after: "Could not access saved pairing. Unlock Keychain, then try again."); return }
        manuallyStopped = false
        sessionRequestedControl = allowControl || reconnectControlAllowed
        encodedFrameCounts = [:]; encodedByteCount = 0
        busy = true; generation += 1
        let token = generation
        sessionInventory = arrangement
        status = "Preparing connected displays…"
        let provider = contentProvider
        captureLifecycle.start { [weak self] in
            // Checked without holding the model: preparation can wait on macOS for a long time.
            guard self?.generation == token else { return }
            var staged: [DisplayCapture] = []
            do {
                let content = try await provider()
                let pending: [DisplayCapture]
                do {
                    guard let self, self.generation == token, self.requireAvailableHostSession() else { return }
                    self.refreshInventory()
                    self.sessionInventory = self.displays
                    let sources = content.displays.filter { display in self.displays.contains { $0.id == display.displayID } }
                    try DisplayCapturePlan.validate(inventory: self.displays, capturableIDs: Set(sources.map(\.displayID)))
                    let videoDelivery = OrderedVideoDelivery { [weak self] frames, losses in
                        guard let self, self.generation == token else { return }
                        self.deliverVideo(frames, losses: losses)
                    }
                    let quality = self.displayQuality.profile(displayCount: sources.count)
                    let frameRate = VideoPacer.frameRate(screens: sources.count, remote: self.remoteConfiguration.enabled, quality: self.displayQuality, target: self.targetFrameRate)
                    let ceiling = VideoPacer.frameRate(screens: 1, remote: self.remoteConfiguration.enabled, quality: self.displayQuality, target: self.targetFrameRate)
                    pending = try sources.map { display in
                        let delivery = LatestFrameDelivery { [weak self] id, jpeg in
                            guard let self, self.generation == token else { return }
                            if let jpeg { self.deliverImage(jpeg, displayID: id) }
                            else { self.latestFrames.removeValue(forKey: id) }
                        }
                        return try DisplayCapture(display: display, quality: quality, frameRate: frameRate, maximumFrameRate: ceiling, remote: self.remoteConfiguration.enabled, onFrame: { id, jpeg in
                            delivery.submit(id: id, jpeg: jpeg)
                        }, onEncodedFrame: { id, frame in videoDelivery.submit(id: id, frame: frame) },
                           onVideoUnavailable: { [weak self] reason in
                            Task { @MainActor in
                                guard let self, self.generation == token else { return }
                                self.degradeToImageUpdates(reason)
                            }
                        }, onFailure: { [weak self] failure in
                            Task { @MainActor in
                                guard let self, self.generation == token else { return }
                                self.captureEnded(failure)
                            }
                        })
                    }
                }
                for capture in pending {
                    staged.append(capture)
                    self?.preparingCaptures = staged
                    try await capture.start()
                    let stillActive: Bool = {
                        guard let self, self.generation == token else { return false }
                        return self.requireAvailableHostSession()
                    }()
                    guard stillActive else {
                        for capture in staged { await capture.stop() }
                        return
                    }
                }
                guard let self, self.generation == token else {
                    for capture in staged { await capture.stop() }
                    return
                }
                self.captures = staged
                self.preparingCaptures = []
                if self.videoUnavailableGeneration == token {
                    self.peerUsesVideo = false
                    staged.forEach { $0.disableVideo() }
                }
                // A capture built after these were last set has to inherit them; `didSet` only
                // reaches the captures that already existed when the value changed.
                let attached = self.isHeadsetAttached
                staged.forEach { $0.setDeliveringVideo(self.peerUsesVideo); $0.setHeadsetAttached(attached) }
                self.server.onStatus = { [weak self] status in self?.status = status }
                self.server.onStopped = { [weak self] reason in self?.recoverRemote(after: reason) }
                self.server.onConnection = { [weak self] connection in self?.attach(connection) }
                try self.server.start(key: plan.key, name: plan.name, port: plan.port,
                                      allowReconnect: plan.allowsReconnect, bindHost: plan.bindHost)
                self.listenerKeepsPairing = true
                if remote != nil && self.remoteConfiguration.keepAwake { self.keepAwake.hold() } else { self.keepAwake.release() }
                // The backoff starts over only once this session has stayed up; see the watchdog.
                self.sharing = true; self.busy = false; self.sharingStartedUptime = self.uptime()
                self.screenPermission = true
                let ready = "Sharing \(self.displays.count) of \(self.availableDisplays.count) connected screens."
                self.status = self.videoUnavailableGeneration == token ? "\(ready) \(self.videoUnavailableReason)" : ready
            } catch {
                for capture in staged { await capture.stop() }
                guard let self, self.generation == token else { return }
                self.preparingCaptures = []
                self.captureEnded(CaptureFailure(error), while: "Could not start sharing")
            }
        }
    }

    // Internal so the behavior harness can exercise reconnect consent without opening a socket.
    func attach(_ connection: DeskConnection) {
        guard requireAvailableHostSession() else { connection.cancel(); return }
        input.release(); controlEnabled = false
        keyboardReceipts.removeAll(); keyboardReceiptOrder.removeAll()
        peerSupportsKeyboardFocus = false
        keyboardFocusMonitor.reset()
        peerSupportsExtendedKeyboardKeys = false
        peerSupportsKeyboardAcknowledgements = false
        peerSupportsStopAcknowledgements = false
        peerSupportsClipboardSync = false
        peerOfferedClipboardSync = false
        peerSupportsSystemShortcutKeys = false
        peerSupportsDockLauncher = false; appLaunchToken = nil
        appLaunchTimeoutTask?.cancel(); appLaunchTimeoutTask = nil
        lastAppLaunch = -.infinity; lastAppCatalog = -.infinity
        channel = connection; connected = true; peerUsesVideo = false; peerSupportsVideo = false; lastKeyframeRequest = [:]
        // The headset has the key now, and the screen it sees may show it.
        hidePairingKey()
        lastHeartbeat = -Double.infinity
        // A local grant in one connection must not become unattended consent after reconnect.
        let reconnectPermitsControl = reconnectControlAllowed
        autoEnablePending = !testMode && sessionRequestedControl && reconnectPermitsControl && !ownerPausedControl && !peerPausedControl
        connection.onMessage = { [weak self, weak connection] message in
            guard let self, let connection, self.channel === connection else { return }
            self.receive(message)
        }
        connection.onState = { [weak self, weak connection] state in
            if case .disconnected(let reason) = state {
                guard let self, self.channel === connection else { return }
                if self.persistentHostingRequested {
                    self.input.release(); self.controlEnabled = false; self.connected = false
                    self.peerSupportsKeyboardFocus = false
                    self.keyboardFocusMonitor.reset()
                    self.peerSupportsExtendedKeyboardKeys = false
                    self.peerSupportsKeyboardAcknowledgements = false
                    self.peerSupportsStopAcknowledgements = false
                    self.peerSupportsClipboardSync = false
                    self.peerOfferedClipboardSync = false
                    self.peerSupportsSystemShortcutKeys = false
                    self.peerSupportsDockLauncher = false
                    self.appLaunchToken = nil
                    self.appLaunchTimeoutTask?.cancel(); self.appLaunchTimeoutTask = nil
                    self.channel = nil; self.peerUsesVideo = false; self.peerSupportsVideo = false
                    self.status = "Disconnected. Your Mac is ready to reconnect."
                } else { self.stop(); self.status = reason }
            }
        }
        connection.send(DeskMessage(kind: "displays", displays: displays))
        // Capture continues across remote disconnects; every capture teardown clears this cache.
        for (id, jpeg) in latestFrames {
            guard requireAvailableHostSession(), channel === connection else { connection.cancel(); return }
            connection.send(DeskMessage(kind: "frame", displayID: id, jpeg: jpeg))
        }
        captures.forEach { $0.requestKeyframe() }
        publishStatus("Connected securely. Enable input on this Mac if needed.")

    }

    func enableInput() {
        refreshControlPermission()
        guard connected, (ProcessInfo.processInfo.systemUptime - lastHeartbeat) < 1.5 else { status = "Connect the headset before enabling input."; return }
        guard requireAvailableHostSession() else { return }
        // Told to the headset too: a heartbeat or Resume Control lands here, and without this the
        // wearer's last word was "Enable input on this Mac if needed."
        guard testMode || inputPermission else { publishStatus(HeadsetNotice.controlNeedsAccessibility); return }
        // A gesture test grants no Mac input. It belongs only to this link
        // and must never clear a stored Mac or headset Stop.
        autoEnablePending = false
        if !testMode {
            ownerPausedControl = false; peerPausedControl = false
            persistControlPauses()
            sessionRequestedControl = true
        }
        controlEnabled = true; rateStart = ProcessInfo.processInfo.systemUptime; rateCount = 0
        publishStatus(testMode ? "Test input enabled. Gestures are counted without moving the pointer." : "Mac control enabled for all shared displays.")
    }

    func revoke(_ reason: String = "Input stopped on this Mac.", ownerPause: Bool = true, peerPause: Bool = false, stopRequestID: String? = nil) {
        autoEnablePending = false
        keyboardFocusMonitor.reset()
        // A later control grant cannot authorize a delayed window move from this one.
        appLaunchToken = nil
        appLaunchTimeoutTask?.cancel(); appLaunchTimeoutTask = nil
        if ownerPause { ownerPausedControl = true }
        if peerPause { peerPausedControl = true }
        if ownerPause || peerPause { persistControlPauses() }
        input.release(); controlEnabled = false
        publishStatus(reason, stopRequestID: stopRequestID)
    }

    /// The owner stopped capture in VisionDesk or the macOS screen-sharing menu.
    /// Keep that decision separate from automatic teardowns and app termination.
    func stopSharingByOwner(headsetNotice: String = HeadsetNotice.stopped) {
        if remoteConfiguration.enabled && !remoteConfiguration.sharingPaused {
            var configuration = remoteConfiguration
            configuration.sharingPaused = true
            adoptRemoteConfiguration(configuration)
        }
        hidePairingKey()
        stop(headsetNotice: headsetNotice)
    }

    /// Ends the session. `retainKeepAwake` is only for stops that rebuild capture — remote
    /// recovery and a display change — so an unattended Mac is not let fall asleep between
    /// tearing capture down and bringing it back. Every other stop releases the hold. A manual
    /// stop also ends any failing recovery run, so the next start gets a fresh recovery budget.
    /// `headsetNotice` is what a connected headset is told about why.
    func stop(manual: Bool = true, retainKeepAwake: Bool = false, headsetNotice: String = HeadsetNotice.stopped) {
        if manual { if !remoteConfiguration.enabled { setLANAvailability(false) }; manuallyStopped = true; resumeTask?.cancel(); resumeTask = nil; backoff.reset() }
        if !retainKeepAwake { keepAwake.release() }
        appLaunchTimeoutTask?.cancel(); appLaunchTimeoutTask = nil
        autoEnablePending = false
        sessionRequestedControl = false
        peerUsesVideo = false; peerSupportsVideo = false
        keyboardReceipts.removeAll(); keyboardReceiptOrder.removeAll()
        peerSupportsKeyboardFocus = false
        keyboardFocusMonitor.reset()
        peerSupportsExtendedKeyboardKeys = false
        peerSupportsKeyboardAcknowledgements = false
        peerSupportsStopAcknowledgements = false
        peerSupportsClipboardSync = false
        peerOfferedClipboardSync = false
        peerSupportsSystemShortcutKeys = false
        peerSupportsDockLauncher = false; appLaunchToken = nil
        advertisedDockApps = []; lastAppCatalog = -Double.infinity
        generation += 1
        input.release(); controlEnabled = false
        listenerKeepsPairing = false
        tellHeadset(headsetNotice)
        let current = channel; channel = nil
        current?.onState = nil; current?.onMessage = nil
        server.stop(); current?.cancel()
        let oldCaptures = captures + preparingCaptures
        captures = []; preparingCaptures = []
        captureLifecycle.stop(oldCaptures, revoke: { $0.requestStop() }, retire: { await $0.stop() })
        sharing = false; busy = false; connected = false; dropCachedScreenContent()
        // A one-session key ends with its session. A remembered key the owner asked to see stays
        // valid, so it hides when its reveal ends instead.
        if pairingKeyHidesAt == nil { pairingKey = "" }
        sessionInventory = nil; sharingStartedUptime = nil
        status = "Sharing stopped."
    }

    private func publishStatus(_ value: String, stopRequestID: String? = nil) {
        status = value
        tellHeadset(value, stopRequestID: stopRequestID)
    }

    /// Sends a status to the connected headset, if there is one.
    private func tellHeadset(_ value: String, stopRequestID: String? = nil) {
        guard let channel else { return }
        let message = headsetStatus(value, stopRequestID: stopRequestID)
        lastHeadsetNotice = value
        lastHeadsetStatus = message
        channel.send(message)
    }

    private func updateCaptureRates() {
        let selected = Set(captures.map(\.id))
        let expandedDisplays = displayDemand.expanded
        for capture in captures {
            let rate = VideoPacer.requestedRate(id: capture.id, displays: selected, expanded: expandedDisplays,
                                                remote: remoteConfiguration.enabled, quality: displayQuality, target: targetFrameRate)
            capture.setPresentationRate(rate)
        }
    }

    func receive(_ message: DeskMessage) {
        guard message.isValid else { revoke("Invalid input received. Re-enable locally after checking the client."); return }
        if message.kind == "displayDemand" {
            // Window hints can only pace existing captures. They have no
            // authority over source selection, input permissions or reconnect.
            guard peerSupportsWindowPacing, connected, let ids = message.fullSizeDisplayIDs else { return }
            if displayDemand.update(Set(ids), available: Set(captures.map(\.id))) {
                updateCaptureRates()
            }
            return
        }
        if message.kind == "capabilities", message.windowPacing == true, !peerSupportsWindowPacing {
            peerSupportsWindowPacing = channel?.send(DeskMessage(kind: "capabilities",
                videoCodec: DeskMessage.supportedVideoCodec, windowPacing: true)) == true
        }
        if message.kind == "frameReceipt" {
            if peerUsesVideo, peerSupportsFrameFeedback, let id = message.displayID,
               let sequence = message.decodedSequence {
                if let duration = captures.first(where: { $0.id == id })?.decoded(sequence) {
                    // Use the same monotonic clock for both ends of the interval.
                    // This includes transport and decode, and excludes physical display scanout.
                    let sample = duration * 1_000
                    decodeRoundTripMS = decodeRoundTripMS.map { $0 + 0.2 * (sample - $0) } ?? sample
                    videoReceipts += 1
                    statisticsDirty = true
                }
            }
            return
        }
        if message.kind == "capabilities", message.atomicClicks == true, !peerSupportsAtomicClicks {
            peerSupportsAtomicClicks = channel?.send(DeskMessage(kind: "capabilities",
                videoCodec: DeskMessage.supportedVideoCodec, atomicClicks: true)) == true
        }
        if message.kind == "capabilities", message.frameFeedback == true, !peerSupportsFrameFeedback {
            peerSupportsFrameFeedback = channel?.send(DeskMessage(kind: "capabilities",
                videoCodec: DeskMessage.supportedVideoCodec, frameFeedback: true)) == true
        }
        if message.kind == "capabilities", message.extendedKeyboardKeys == true, !peerSupportsExtendedKeyboardKeys {
            peerSupportsExtendedKeyboardKeys = channel?.send(DeskMessage.extendedKeyboardCapabilities) == true
        }
        if message.kind == "capabilities", message.keyboardFocus == true, !peerSupportsKeyboardFocus {
            peerSupportsKeyboardFocus = channel?.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, keyboardFocus: true)) == true
        }
        if message.kind == "capabilities", message.keyboardAcknowledgements == true, !peerSupportsKeyboardAcknowledgements {
            peerSupportsKeyboardAcknowledgements = channel?.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                                                             keyboardAcknowledgements: true)) == true
        }
        if message.kind == "capabilities", message.stopAcknowledgements == true, !peerSupportsStopAcknowledgements {
            peerSupportsStopAcknowledgements = channel?.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                                                         stopAcknowledgements: true)) == true
        }
        if message.kind == "capabilities", message.systemShortcutKeys == true, !peerSupportsSystemShortcutKeys {
            peerSupportsSystemShortcutKeys = channel?.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                                                       systemShortcutKeys: true)) == true
        }
        if message.kind == "capabilities", message.clipboardSync == true, !peerSupportsClipboardSync {
            if connected { peerOfferedClipboardSync = true }
            if allowClipboard {
                peerSupportsClipboardSync = channel?.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                                                      clipboardSync: true)) == true
            }
        }
        if message.kind == "requestClipboard" { sendClipboard(message); return }
        if message.kind == "clipboard" { receiveClipboard(message); return }
        if message.kind == "capabilities", message.dockLauncher == true, !peerSupportsDockLauncher {
            peerSupportsDockLauncher = true
            sendDockApps()
        }
        if message.kind == "requestApps" { sendDockApps(); return }
        if message.kind == "launchApp" { launchDockApp(message); return }
        if message.kind == "capabilities", message.videoCodec == DeskMessage.supportedVideoCodec {
            let initialOffer = !peerSupportsVideo
            peerSupportsVideo = true
            peerUsesVideo = !captures.isEmpty && captures.allSatisfy(\.isEncodingVideo)
            if initialOffer { captures.forEach { $0.requestKeyframe() } }
            return
        }
        if message.kind == "keyframe", let id = message.displayID {
            requestKeyframe(displayID: id)
            return
        }
        if message.kind == "heartbeat" {
            lastHeartbeat = ProcessInfo.processInfo.systemUptime
            if autoEnablePending, testMode || !ownerPausedControl, !controlEnabled { autoEnablePending = false; enableInput() }
            return
        }
        if message.kind == "stop" {
            let requestID = peerSupportsStopAcknowledgements ? message.stopRequestID : nil
            revoke("Input stopped from Vision Pro.", ownerPause: false, peerPause: true, stopRequestID: requestID)
            return
        }
        if message.kind == "requestControl" {
            guard reconnectControlAllowed, !ownerPausedControl else {
                publishStatus(testMode ? "Choose Enable Test Input on this Mac to count gestures."
                                       : HeadsetNotice.controlRefused(remote: true, allowed: reconnectControlAllowed))
                return
            }
            enableInput(); return
        }
        func keyboardReply(_ result: String) {
            guard peerSupportsKeyboardAcknowledgements, let request = message.keyboardRequestID else { return }
            if result != "busy", let id = UUID(uuidString: request), keyboardReceipts[id] == nil {
                if keyboardReceiptOrder.count >= 64 {
                    keyboardReceipts.removeValue(forKey: keyboardReceiptOrder.removeFirst())
                }
                keyboardReceiptOrder.append(id)
                keyboardReceipts[id] = result
            }
            channel?.send(DeskMessage(kind: "keyboardResult", keyboardRequestID: request, keyboardResult: result))
        }
        guard message.kind == "input" else { return }
        guard message.action != "primaryClick" || peerSupportsAtomicClicks else { return }
        guard message.keyboardRequestID == nil || peerSupportsKeyboardAcknowledgements else { return }
        if message.action == "key", let key = message.text, DeskMessage.systemKeys.contains(key),
           !peerSupportsSystemShortcutKeys {
            keyboardReply("rejected"); return
        }
        guard controlEnabled else { keyboardReply("rejected"); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard (now - lastHeartbeat) < 1.5 else { keyboardReply("rejected"); releaseForStaleHeartbeat(); return }
        if (now - rateStart) >= 1 { rateStart = now; rateCount = 0 }
        rateCount += 1
        if rateCount > 240, message.action != "leftUp" { keyboardReply("busy"); return }
        guard let id = message.displayID else {
            keyboardReply("rejected")
            revoke("Input targeted an unknown display."); return
        }
        let isShared = displays.contains(where: { $0.id == id })
        guard isShared, InputOutput.isOnlineDisplay(id) else {
            keyboardReply("rejected")
            revoke(isShared ? "The targeted display went offline. Input released."
                            : "Input targeted an unshared display. Re-enable locally after checking the client.",
                   ownerPause: !isShared)
            return
        }
        if !testMode, !refreshControlPermission() { keyboardReply("rejected"); return }
        if let request = message.keyboardRequestID, let id = UUID(uuidString: request),
           let receipt = keyboardReceipts[id] {
            keyboardReply(receipt); return
        }
        guard requireAvailableHostSession() else { keyboardReply("rejected"); return }
        if displayDemand.acceptedInput(on: id, at: now) { updateCaptureRates() }
        inputCount += 1; lastInput = "\(message.action ?? "Input") · display \(id)"
        if testMode { keyboardReply("rejected") }
        else {
            let result = input.apply(message)
            keyboardReply(result.rawValue)
            if result == .posted, peerSupportsKeyboardFocus,
               message.action == "leftUp" || message.action == "primaryClick" || message.action == "doubleClick",
               let display = displays.first(where: { $0.id == id }),
               let x = message.x, let y = message.y, let point = display.point(x: x, y: y) {
                keyboardFocusMonitor.selected(display, at: point)
            }
        }
    }

    private func canSyncClipboard() -> Bool {
        allowClipboard && connected && controlEnabled && !testMode && peerSupportsClipboardSync
            && (ProcessInfo.processInfo.systemUptime - lastHeartbeat) < 1.5
            && refreshControlPermission()
            && requireAvailableHostSession()
    }

    private func sendClipboard(_ message: DeskMessage) {
        guard canSyncClipboard(), channel != nil else { return }
        let text = readClipboard() ?? ""
        guard text.utf8.count <= DeskMessage.maximumClipboardBytes else {
            publishStatus(DeskMessage.clipboardTooLargeStatus)
            return
        }
        channel?.send(DeskMessage(kind: "clipboard", clipboardText: text, clipboardRequestID: message.clipboardRequestID))
    }

    private func receiveClipboard(_ message: DeskMessage) {
        guard canSyncClipboard(), let text = message.clipboardText else { return }
        writeClipboard(text)
    }

    @discardableResult
    private func sendDockApps() -> Bool {
        guard peerSupportsDockLauncher, let channel, requireAvailableHostSession() else { return false }
        let now = uptime()
        let refreshed = now - lastAppCatalog >= 1
        let apps = refreshed ? dockAppLauncher.catalog() : advertisedDockApps
        guard channel.send(DeskMessage(kind: "apps", dockApps: apps, appPlacement: true)) else { return false }
        if refreshed {
            lastAppCatalog = now
            advertisedDockApps = apps
            Task { [weak self, dockAppLauncher] in
                if await dockAppLauncher.loadMissingIcons() { self?.sendLoadedDockIcons() }
            }
        }
        return true
    }

    /// The headset replaces its list, so the names already on screen simply gain their icons.
    private func sendLoadedDockIcons() {
        guard peerSupportsDockLauncher, let channel, !advertisedDockApps.isEmpty,
              requireAvailableHostSession(suspendActive: false) else { return }
        advertisedDockApps = dockAppLauncher.withLoadedIcons(advertisedDockApps)
        channel.send(DeskMessage(kind: "apps", dockApps: advertisedDockApps, appPlacement: true))
    }

    private func launchDockApp(_ message: DeskMessage) {
        guard peerSupportsDockLauncher, let connection = channel,
              let id = message.appID, let requestID = message.appRequestID else { return }
        func reply(to destination: DeskConnection, _ succeeded: Bool, _ status: String) {
            destination.send(DeskMessage(kind: "appLaunchResult", status: status,
                appID: id, appRequestID: requestID, appLaunchSucceeded: succeeded))
        }
        let target: DisplayInfo?
        if let displayID = message.displayID {
            guard let display = displays.first(where: { $0.id == displayID }), InputOutput.isOnlineDisplay(displayID) else {
                reply(to: connection, false, "The selected Mac screen is no longer shared. Choose another screen."); return
            }
            target = display
        } else { target = nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard connected, controlEnabled, !testMode, now - lastHeartbeat < 1.5, input.hasPermission else {
            reply(to: connection, false, "Enable Mac control before opening apps."); return
        }
        guard !appLaunchInFlight, now - lastAppLaunch >= 1 else {
            reply(to: connection, false, "An app is already opening. Try again in a moment."); return
        }
        guard requireAvailableHostSession() else { reply(to: connection, false, Self.pausedUntilUnlockedStatus); return }
        lastAppLaunch = now
        let token = generation
        let launchToken = UUID()
        appLaunchToken = launchToken
        appLaunchTimeoutTask?.cancel(); appLaunchTimeoutTask = nil
        dockAppLauncher.launch(id: id, target: target, canRoute: { [weak self, weak connection] in
            guard let self, let connection, self.channel === connection, self.generation == token,
                  self.appLaunchToken == launchToken, self.connected, self.controlEnabled, !self.testMode,
                  ProcessInfo.processInfo.systemUptime - self.lastHeartbeat < 1.5, self.input.hasPermission,
                  self.requireAvailableHostSession() else { return false }
            return target.map { self.displays.contains($0) && InputOutput.isOnlineDisplay($0.id) } ?? true
        }) { [weak self, weak connection] outcome in
            guard let self, self.generation == token, self.appLaunchToken == launchToken, let connection, self.channel === connection else { return }
            self.appLaunchToken = nil
            self.appLaunchTimeoutTask?.cancel(); self.appLaunchTimeoutTask = nil
            let status: String
            if !outcome.opened { status = "Could not open this app. Refresh Mac apps and try again." }
            else if outcome.placed == true { status = "App opened on the selected Mac screen." }
            else if outcome.placed == false { status = "App opened, but its window could not be moved to the selected screen. It may have no movable window." }
            else { status = "App opened on your Mac." }
            reply(to: connection, outcome.succeeded, status)
        }
        guard appLaunchToken == launchToken else { return }
        appLaunchTimeoutTask = Task { @MainActor [weak self, weak connection] in
            // Report before the client's ten-second wait expires.
            try? await Task.sleep(nanoseconds: 9_000_000_000)
            guard !Task.isCancelled, let self, self.generation == token, self.appLaunchToken == launchToken,
                  let connection, self.channel === connection else { return }
            self.appLaunchToken = nil
            self.appLaunchTimeoutTask = nil
            reply(to: connection, false, "The app took too long to respond. Check your Mac before trying again.")
        }
    }

    /// The single response to a headset that stopped sending heartbeats, wherever it is noticed
    /// first. Input is released at once and control is re-armed for when heartbeats resume.
    ///
    /// The watchdog always answered this way, but an input that reached `receive` first after a
    /// stall — a main thread blocked past the window, then a queued burst with an input ahead of
    /// the next heartbeat — took the owner-pause path instead, and control stayed off until
    /// someone came to the Mac. Consent is unchanged: an owner or headset Stop still holds, and
    /// re-arming requires a grant this connection already had.
    private func releaseForStaleHeartbeat() {
        let wasTesting = testMode && controlEnabled
        revoke("Headset stopped responding. Input released.", ownerPause: false)
        // A test may resume on this same link after a short stall. Stop,
        // reconnect and either mode change all clear that pending grant.
        autoEnablePending = wasTesting || (sessionRequestedControl && !ownerPausedControl && !peerPausedControl)
    }

    // MARK: Hooks for remote access
    //
    // The remote access actions live in `CompanionModel+RemoteAccess.swift`. These are the changes
    // they make to this file's private session and consent state.

    /// Saves new remote preferences. The only way they change.
    func adoptRemoteConfiguration(_ configuration: RemoteHostConfiguration) {
        remoteConfiguration = configuration
        saveRemoteConfiguration(configuration)
    }

    /// The owner allowed the remote headset to control this Mac. A connected headset gets control at
    /// its next heartbeat, and one that reconnects at attach, unless it stopped control itself.
    func grantStandingControl() {
        ownerPausedControl = false
        persistControlPauses()
        sessionRequestedControl = true
        autoEnablePending = !testMode && connected && !controlEnabled && !peerPausedControl
    }

    /// The owner withdrew remote control. It ends now, and neither the headset nor a heartbeat can
    /// turn it back on; only the owner can.
    func withdrawStandingControl() {
        sessionRequestedControl = false
        revoke(HeadsetNotice.controlTurnedOff, ownerPause: true)
    }

    /// Holds the Mac awake while a remote host shares with the preference on, and lets go at once
    /// when the preference is off.
    func applyKeepAwakePreference() {
        if !remoteConfiguration.keepAwake { keepAwake.release() } else if sharing { keepAwake.hold() }
    }

    /// Puts the remembered key on screen until `seconds` pass, a headset connects or the owner hides
    /// it. Nothing logs it: the key exists only in `pairingKey`.
    func revealPairingKey(_ key: PairingKey, for seconds: TimeInterval) {
        keyHideTask?.cancel()
        dropCachedScreenContent()
        pairingKey = key.displayValue
        pairingKeyHidesAt = Date().addingTimeInterval(seconds)
        keyHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.hidePairingKey()
        }
    }

    func hidePairingKey() {
        keyHideTask?.cancel(); keyHideTask = nil
        if !pairingKey.isEmpty {
            pairingKey = ""
            dropCachedScreenContent()
        }
        if pairingKeyHidesAt != nil { pairingKeyHidesAt = nil }
    }

    /// Drops cached screen images before a key goes on screen.
    func dropCachedScreenContent() { latestFrames = [:] }

    /// Keeps the newest JPEG for reconnect and sends it to a headset watching images.
    /// Idle repeats still count as capture activity and refresh the headset's display.
    func deliverImage(_ jpeg: Data, displayID id: UInt32) {
        guard requireAvailableHostSession() else { return }
        if pairingKey.isEmpty { latestFrames[id] = jpeg }
        imageDelivered.send(id)
        guard !peerUsesVideo, pairingKey.isEmpty, let channel else { return }
        if channel.send(DeskMessage(kind: "frame", displayID: id, jpeg: jpeg)) { framesSent += 1 }
        else { framesDropped += 1 }
    }

    /// Counts encoded frames, promotes the session to video once every display can carry it,
    /// and sends the frames to the headset. Counting happens even with nobody attached.
    func deliverVideo(_ frames: [(UInt32, EncodedVideoFrame)], losses: Set<UInt32>) {
        for (id, frame) in frames { encodedFrameCounts[id, default: 0] += 1; encodedByteCount += frame.payload.count }
        videoSendRecovery.requireKeyframes(for: Array(losses))
        for id in losses { requestKeyframe(displayID: id) }
        if !peerUsesVideo, peerSupportsVideo, !captures.isEmpty, captures.allSatisfy(\.isEncodingVideo) {
            peerUsesVideo = true; captures.forEach { $0.requestKeyframe() }
        }
        guard peerUsesVideo, channel != nil else { return }
        for (id, frame) in frames {
            guard requireAvailableHostSession(), let channel else { return }
            guard videoSendRecovery.allows(id: id, isKeyframe: frame.isKeyframe) else {
                // The replacement keyframe can be refused too. Keep asking; the limiter paces it.
                framesDropped += 1; requestKeyframe(displayID: id); continue
            }
            let sent = channel.send(DeskMessage(kind: "video", displayID: id, video: frame))
            videoSendRecovery.record(id: id, isKeyframe: frame.isKeyframe, sent: sent)
            if sent {
                framesSent += 1
                if peerSupportsFrameFeedback { captures.first { $0.id == id }?.sent(frame.sequence) }
            } else { framesDropped += 1; requestKeyframe(displayID: id) }
        }
    }

    /// Hands a display back to the JPEG path after its hardware encoder gave up.
    ///
    /// Capture itself is still healthy, so restarting it would only build a fresh encoder with a
    /// cleared failure latch and arrive back here — the loop this exists to break. Clearing
    /// `peerUsesVideo` is what actually re-opens image delivery: once it is set, the JPEG branch
    /// is skipped for every display, so a session that loses one encoder would otherwise show
    /// nothing at all on that screen. Promotion back to video cannot race this, because it
    /// requires every capture to report `isEncodingVideo`, and the failed one no longer does.
    func degradeToImageUpdates(_ reason: String) {
        guard peerUsesVideo || sharing || busy else { return }
        if busy { videoUnavailableGeneration = generation; videoUnavailableReason = reason }
        peerUsesVideo = false
        lastKeyframeRequest = [:]
        // Image delivery is global, so the switch has to be too. A capture left encoding still
        // treats its JPEG as a background preview and emits it twice a second, which would show
        // as half-second lag on the three healthy displays while the failed one ran at full
        // rate. Latching every capture off also stops paying for encoders nothing consumes.
        captures.forEach { $0.disableVideo() }
        // Re-send the cached image immediately so the display is not left on its last video
        // frame until the next capture callback happens to arrive.
        let cachedFrames = latestFrames
        for (id, jpeg) in cachedFrames {
            guard channel != nil else { break }
            guard requireAvailableHostSession(), let channel else { return }
            if channel.send(DeskMessage(kind: "frame", displayID: id, jpeg: jpeg)) { framesSent += 1 }
        }
        publishStatus(reason)
    }

    deinit {
        timer?.invalidate()
        resumeTask?.cancel(); keyHideTask?.cancel()
        appLaunchTimeoutTask?.cancel()
        keepAwake.release()
    }

    /// Source drops and peer requests share a limiter so congestion cannot force an IDR on
    /// every encoder submission. Periodic keyframes remain available for eventual recovery.
    @discardableResult
    func requestKeyframe(displayID: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard displays.contains(where: { $0.id == displayID }),
              now - (lastKeyframeRequest[displayID] ?? -.infinity) >= 0.5 else { return false }
        lastKeyframeRequest[displayID] = now
        captures.first(where: { $0.id == displayID })?.requestKeyframe()
        return true
    }

    /// Starts the recovery schedule over once a session has stayed up, then runs the self-heal
    /// backstop. Both read the injected uptime.
    private func maintainUnattendedHosting(at now: TimeInterval) {
        if sharing, let started = sharingStartedUptime, RemoteRecoveryBackoff.isStable(sharingFor: now - started) { backoff.reset() }
        selfHealRemoteHosting(now: now)
    }

    /// A still screen produces no more frames to repeat a refused request, so ask from the clock.
    func retryMissingKeyframes() {
        guard peerUsesVideo, channel != nil else { return }
        for id in videoSendRecovery.waiting { requestKeyframe(displayID: id) }
    }

    func pixelWidths(of displays: [DisplayInfo]) -> [UInt32: Int] {
        Dictionary(displays.map { ($0.id, backingPixelWidth($0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// Why the chosen refresh rate has no effect right now, or nil when it applies.
    var refreshRateLimit: String? {
        if remoteConfiguration.enabled { return "Private VPN connections use up to 30 Hz." }
        if displayQuality == .efficient { return "Efficient picture quality uses up to 60 Hz for one screen and 30 Hz for several." }
        return nil
    }

    private func watchdog() {
        if statisticsDirty { statisticsDirty = false; objectWillChange.send() }
        maintainUnattendedHosting(at: uptime())
        let now = ProcessInfo.processInfo.systemUptime
        if displayDemand.expire(at: now) { updateCaptureRates() }
        retryMissingKeyframes()
        // Keep prompt revocation checks while controlling, but do not query TCC at 4Hz idle.
        if controlEnabled || now - lastIdlePermissionProbe >= 2 {
            refreshControlPermission()
            lastIdlePermissionProbe = now
        }
        guard controlEnabled else { return }
        if peerSupportsKeyboardFocus, connected, !testMode, now - lastHeartbeat < 1.5 {
            keyboardFocusMonitor.tick()
        }
        if (now - lastHeartbeat) >= 1.5 {
            releaseForStaleHeartbeat()
        }
        else if let started = input.dragStarted, (now - started) >= 30 {
            // release() clears dragStarted. A safety timeout must not require a person at the Mac.
            revoke("Drag time limit reached. Input released.", ownerPause: false)
            autoEnablePending = sessionRequestedControl && !ownerPausedControl && !peerPausedControl
        }
    }
}
