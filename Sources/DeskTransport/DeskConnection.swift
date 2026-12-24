import Foundation
import Network
import DeskCore

public enum DeskLinkState: Equatable, Sendable {
    case connecting
    case ready
    case disconnected(String)
}

/// An authenticated, single-use channel. All callbacks are serialized on the main actor.
@MainActor
public final class DeskConnection {
    public var onMessage: ((DeskMessage) -> Void)?
    public var onState: ((DeskLinkState) -> Void)?

    private let connection: NWConnection
    private let cancelSlot = CancelSlot()
    private let handshakeTimeout: TimeInterval
    private let frameTimeout: TimeInterval
    private let idleTimeout: TimeInterval?
    private var hasStarted = false
    private var isReady = false
    private var isStopped = false
    private var deadline: DispatchWorkItem?
    private var waitingFailure: String?
    private var frameDeadline: DispatchWorkItem?
    private var idleDeadline: DispatchWorkItem?
    private var idleGeneration: UInt64 = 0
    private var frameGeneration: UInt64 = 0
    private var lastInboundUptime: TimeInterval = 0
    private var frameStartedUptime: TimeInterval?
    private var isReceivingFrame: Bool { frameStartedUptime != nil }
    private var messageDecodeTask: Task<Void, Never>?
    public private(set) var pendingBytes = 0
    public private(set) var droppedFrameCount: UInt64 = 0
    private let maximumPendingBytes: Int
    private let controlReserveBytes = 65_536
    // Screen content should drop while it is still near live, not accumulate seconds of video.
    private let maximumScreenPendingBytes = 512 * 1_024
    /// Capacity is reserved for every display slot the protocol allows, whether or not it is
    /// streaming, so a display that starts late never has to win its share back from the others.
    static let maximumSharedDisplays = DeskMessage.maximumSharedDisplays
    private var screenPendingByDisplay: [UInt32: Int] = [:]
    /// True once the peer has advertised `DeskMessage.binaryWireFormat`. This gates only what this
    /// side may send, so a session starts as pure JSON and is only ever upgraded from there.
    public private(set) var isUsingBinaryWireFormat = false
    /// True once this side has advertised the binary format. This gates only what it may receive,
    /// mirroring the sender's rule so a peer cannot use a format it was never offered.
    private var didAdvertiseBinary = false
    /// At most one capabilities message leaves this side per connection, so an advertisement and
    /// an acknowledgement can never go on answering each other.
    private var hasSentCapabilities = false
    // The server's lifecycle observer is independent of the application's callbacks.
    var stateObserver: ((DeskLinkState) -> Void)?

    public convenience init(endpoint: NWEndpoint, key: PairingKey) {
        // Only the headset sends periodic heartbeats. A paused Mac screen is
        // handled by freshness gating, not an inbound-idle disconnect on the client.
        self.init(connection: NWConnection(to: endpoint, using: SecureParameters.make(key: key)), idleTimeout: nil)
    }

    init(connection: NWConnection, handshakeTimeout: TimeInterval = 10, frameTimeout: TimeInterval = 10, idleTimeout: TimeInterval? = 10, maximumPendingBytes: Int = 8 * 1_024 * 1_024) {
        precondition(maximumPendingBytes > 65_536 && handshakeTimeout > 0 && frameTimeout > 0 && (idleTimeout == nil || idleTimeout! > 0))
        self.connection = connection
        self.handshakeTimeout = handshakeTimeout
        self.frameTimeout = frameTimeout
        self.idleTimeout = idleTimeout
        self.maximumPendingBytes = maximumPendingBytes
    }

    deinit { cancelSlot.cancel() }

    public func start() {
        guard !hasStarted, !isStopped else { return }
        hasStarted = true
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.handle(state) }
        }
        let deadline = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isReady else { return }
                self.finish(self.waitingFailure.map { "Connection attempt timed out. \($0)" } ?? "Pairing timed out. Check the key and local network.")
            }
        }
        self.deadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + handshakeTimeout, execute: deadline)
        publish(.connecting)
        guard !isStopped else { return }
        let activeConnection = connection
        cancelSlot.replace { activeConnection.cancel() }
        connection.start(queue: .main)
    }

    /// Returns false for a dropped video frame, closed channel, or invalid message.
    /// The bounded control reserve avoids placing input behind an unlimited video queue.
    @discardableResult
    public func send(_ message: DeskMessage) -> Bool {
        guard isReady, !isStopped else { return false }
        // Receipts are cumulative. Skip one under pressure, keeping input ahead
        // of diagnostics and keeping the control reserve free for button-up.
        if message.kind == "frameReceipt", pendingBytes >= 16_384 { return false }
        let outgoing = advertising(message)
        // Compressed video is screen content on exactly the same terms as a JPEG frame: it is
        // droppable, it is bounded by the same queue, and it never reaches into the control
        // reserve. Everything else is control and must not be silently discarded.
        let isScreenContent = outgoing.kind == "frame" || outgoing.kind == "video"
        let displayID = outgoing.displayID ?? 0
        let byteBudget = isScreenContent ? availableScreenBytes(displayID: displayID) : maximumPendingBytes - pendingBytes
        let frame: Data
        do {
            // Screen content skips base64 and JSON once the peer has said it accepts a binary
            // body. Control stays JSON on every connection: it is small, its decode is inline,
            // and keeping one format for it means negotiation can never strand a command. This is
            // a narrower test than `isScreenContent`, which governs queueing: a frame the binary
            // header cannot represent exactly is still droppable screen content, sent as JSON.
            frame = isUsingBinaryWireFormat && FrameCodec.supportsBinaryBody(outgoing)
                ? try FrameCodec.encodeBinary(outgoing, byteBudget: byteBudget)
                : try FrameCodec.encode(outgoing, byteBudget: byteBudget)
        } catch FrameError.exceedsByteBudget {
            // Large optional replies can wait. Losing one is no reason to end the session.
            if ["frameReceipt", "apps", "clipboard"].contains(outgoing.kind) { return false }
            if isScreenContent {
                droppedFrameCount &+= 1
            } else {
                // Failing closed lets the receiver release any held mouse button.
                finish("The connection is too slow for control. Reconnect and try again.")
            }
            return false
        } catch {
            // Invalid local capture output must not terminate an otherwise healthy stream.
            return false
        }
        let frameBytes = frame.count
        // Recorded only once the frame is committed to the queue, so a dropped or refused
        // advertisement never leaves this side believing the peer was told something.
        if outgoing.kind == "capabilities" {
            hasSentCapabilities = true
            didAdvertiseBinary = didAdvertiseBinary || outgoing.wireFormat == DeskMessage.binaryWireFormat
        }
        pendingBytes += frameBytes
        if isScreenContent {
            screenPendingByDisplay[displayID, default: 0] += frameBytes
        }
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, !self.isStopped else { return }
                // Clamped rather than asserted: a completion that somehow ran twice must not
                // leave a negative counter, which would silently widen every budget below.
                self.pendingBytes = max(0, self.pendingBytes - frameBytes)
                if isScreenContent {
                    let remaining = max(0, self.screenPendingByDisplay[displayID, default: 0] - frameBytes)
                    if remaining == 0 { self.screenPendingByDisplay.removeValue(forKey: displayID) }
                    else { self.screenPendingByDisplay[displayID] = remaining }
                }
                if error != nil { self.finish("The secure connection was interrupted.") }
            }
        })
        return true
    }

    /// The ceiling all screen content shares. Control keeps its reserve outside it.
    private var screenCeilingBytes: Int { maximumPendingBytes - controlReserveBytes }

    /// What one display may always queue, no matter what the other displays are doing.
    private var displayReservationBytes: Int { min(maximumScreenPendingBytes, screenCeilingBytes) }

    /// Capacity above the sum of every display's reservation. One access unit too large for a
    /// reservation may borrow from here; the reservations themselves are never borrowable.
    private var screenSurplusBytes: Int {
        max(0, screenCeilingBytes - displayReservationBytes * Self.maximumSharedDisplays)
    }

    /// The largest screen message this display can queue right now.
    ///
    /// A keyframe can legitimately exceed a per-display reservation — the encoder's burst
    /// allowance permits it, and refusing it only provokes another, equally large keyframe. So a
    /// display whose own queue is empty may borrow the shared surplus for exactly one such frame.
    /// Only the bytes a display holds *above* its reservation count against that surplus, which
    /// is what keeps an oversize frame on one display from spending the capacity another display
    /// is entitled to: every display retains a full reservation even at the global ceiling.
    /// A display that has already borrowed is held to its reservation, so one large frame still
    /// cannot authorize a backlog queued behind it.
    private func availableScreenBytes(displayID: UInt32) -> Int {
        let reservation = displayReservationBytes
        let displayPending = screenPendingByDisplay[displayID, default: 0]
        let borrowed = screenPendingByDisplay.values.reduce(0) { $0 + max(0, $1 - reservation) }
        let allowance = displayPending == 0
            ? reservation + max(0, screenSurplusBytes - borrowed)
            : reservation
        // pendingBytes includes every display and control, so this also enforces the global cap.
        return min(allowance - displayPending, screenCeilingBytes - pendingBytes)
    }

    /// Cancels immediately. The receiver must release input when the channel closes.
    var endpointHost: String? {
        guard case let .hostPort(host, _) = connection.endpoint else { return nil }
        return String(describing: host)
    }

    public func cancel() {
        finish("Disconnected.")
    }

    private func handle(_ state: NWConnection.State) {
        guard !isStopped else { return }
        switch state {
        case .ready:
            waitingFailure = nil
            guard !isReady else { return }
            guard SecureParameters.isAuthenticated(connection) else {
                finish("The connection did not negotiate the required security.")
                return
            }
            isReady = true
            deadline?.cancel()
            deadline = nil
            publish(.ready)
            if !isStopped { receiveHeader() }
        case .failed(let error):
            finish(ConnectionProblem(error).message)
        case .cancelled:
            finish("Disconnected.")
        case .waiting(let error):
            // Keep waiting within the existing deadline, but retain the actual cause if
            // the network never progresses. Do not turn a recoverable wait into a failure.
            waitingFailure = ConnectionProblem(error).message
        case .preparing:
            waitingFailure = nil
        case .setup:
            break
        @unknown default:
            finish("The connection entered an unsupported state.")
        }
    }

    private func receiveHeader() {
        guard isReady, !isStopped else { return }
        beginIdleDeadline()
        receiveComponent(length: FrameCodec.headerLength, isHeader: true) { [weak self] data, complete in
            guard let self, !self.isStopped else { return }
            do {
                let length = try FrameCodec.payloadLength(from: data)
                guard !complete else {
                    self.finish("Truncated frame.")
                    return
                }
                self.receivePayload(length: length)
            } catch FrameError.invalidLength {
                self.finish("Invalid message length.")
            } catch {
                self.finish("Truncated frame.")
            }
        }
    }

    private func receivePayload(length: Int) {
        guard !isStopped else { return }
        receiveComponent(length: length, isHeader: false) { [weak self] data, complete in
            guard let self, !self.isStopped else { return }
            self.frameStartedUptime = nil
            // Read as of this frame's arrival, not as of its decode: a body that reached this
            // side before it advertised the binary format is judged by the rule in force then.
            let allowsBinary = self.didAdvertiseBinary
            // Ordinary input/heartbeat messages are tiny, and negotiated binary `\0VD1` frames use
            // a fixed 36-byte header over a zero-copy slice: decode both inline without a Task
            // scheduling hop. Keep bulky JSON payloads on the background parsing path.
            if length <= 4_096 || (allowsBinary && FrameCodec.isBinaryBody(data)) {
                self.deliverDecoded(try? FrameCodec.decode(data, expectedLength: length, allowsBinary: allowsBinary), complete: complete)
                return
            }
            // Video parsing must not occupy the headset UI thread while it is handling gestures.
            // Read only one message at a time to preserve wire ordering.
            self.messageDecodeTask = Task { @MainActor [weak self] in
                let message = await Task.detached(priority: .userInitiated) {
                    try? FrameCodec.decode(data, expectedLength: length, allowsBinary: allowsBinary)
                }.value
                guard let self, !self.isStopped, !Task.isCancelled else { return }
                self.messageDecodeTask = nil
                self.deliverDecoded(message, complete: complete)
            }
        }
    }

    private func deliverDecoded(_ message: DeskMessage?, complete: Bool) {
        guard !isStopped else { return }
        guard let message else { finish("Invalid message."); return }
        let peerAdvertisedBinary = observeAdvertisement(in: message)
        onMessage?(message)
        guard !isStopped else { return }
        if peerAdvertisedBinary, !hasSentCapabilities {
            send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec))
            guard !isStopped else { return }
        }
        if complete { finish("The other device disconnected.") }
        else { receiveHeader() }
    }

    /// Attaches this transport's optional binary-body capability to an application's existing
    /// H.264 advertisement, so neither application has to know the wire format exists. An
    /// advertisement the caller built itself is left exactly as written.
    private func advertising(_ message: DeskMessage) -> DeskMessage {
        guard message.kind == "capabilities",
              message.videoCodec == DeskMessage.supportedVideoCodec,
              message.wireFormat == nil else { return message }
        var advertised = message
        advertised.wireFormat = DeskMessage.binaryWireFormat
        return advertised
    }

    /// Records a peer's binary-body advertisement and returns whether this side should emit a
    /// fallback acknowledgement if the application does not send its own capabilities response.
    ///
    /// Enabling `isUsingBinaryWireFormat` before `onMessage` lets a reply stream sent inside
    /// `onMessage` use binary immediately, while deferring the fallback acknowledgement until
    /// after `onMessage` avoids emitting a duplicate, bare `capabilities` message when the
    /// application replies with its own feature flags. An unrecognized format is ignored.
    private func observeAdvertisement(in message: DeskMessage) -> Bool {
        guard message.kind == "capabilities",
              message.wireFormat == DeskMessage.binaryWireFormat else { return false }
        isUsingBinaryWireFormat = true
        return true
    }

    @MainActor
    private final class ReceiveBuffer {
        var data = Data()

        init(capacity: Int) { data.reserveCapacity(capacity) }
    }

    private func receiveComponent(length: Int, isHeader: Bool, buffer: ReceiveBuffer? = nil, completion: @escaping (Data, Bool) -> Void) {
        guard !isStopped else { return }
        let received = buffer?.data.count ?? 0
        let remaining = length - received
        // Detect the first header byte promptly. After that the stall deadline already runs.
        connection.receive(minimumIncompleteLength: isHeader ? 1 : remaining, maximumLength: remaining) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.isStopped else { return }
                if data?.isEmpty == false, !self.isReceivingFrame { self.beginFrameDeadline() }
                guard error == nil else {
                    self.finish(self.isReceivingFrame ? "Truncated frame." : "The secure connection was interrupted.")
                    return
                }
                guard let data, !data.isEmpty else {
                    self.finish(isHeader && received == 0 ? "The other device disconnected." : "Truncated frame.")
                    return
                }
                // Network.framework usually supplies the complete body. Hand that allocation to
                // the decoder directly. Only fragmented components need a separate accumulator.
                if received == 0, data.count == length {
                    completion(data, complete)
                    return
                }
                let buffer = buffer ?? ReceiveBuffer(capacity: length)
                buffer.data.append(data)
                if buffer.data.count == length {
                    completion(buffer.data, complete)
                } else if complete {
                    self.finish("Truncated frame.")
                } else {
                    self.receiveComponent(length: length, isHeader: isHeader, buffer: buffer, completion: completion)
                }
            }
        }
    }

    private func beginIdleDeadline() {
        guard let idleTimeout else { return }
        lastInboundUptime = ProcessInfo.processInfo.systemUptime
        guard idleDeadline == nil else { return }
        scheduleIdleDeadline(after: idleTimeout)
    }

    private func scheduleIdleDeadline(after delay: TimeInterval) {
        guard let idleTimeout else { return }
        idleGeneration &+= 1
        let generation = idleGeneration
        let deadline = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isStopped, self.idleDeadline != nil, self.idleGeneration == generation else { return }
                // Leave in-flight frames to `frameDeadline` and background JSON decodes to finish;
                // `receiveHeader()` re-arms the idle deadline once delivery completes.
                if self.isReceivingFrame || self.messageDecodeTask != nil {
                    self.idleDeadline = nil
                    return
                }
                let remaining = idleTimeout - (ProcessInfo.processInfo.systemUptime - self.lastInboundUptime)
                if remaining > 0.005 {
                    self.scheduleIdleDeadline(after: remaining)
                    return
                }
                self.idleDeadline = nil
                self.finish("The other device stopped responding. Reconnect and try again.")
            }
        }
        idleDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: deadline)
    }

    private func beginFrameDeadline() {
        frameStartedUptime = ProcessInfo.processInfo.systemUptime
        guard frameDeadline == nil else { return }
        scheduleFrameDeadline(after: frameTimeout)
    }

    private func scheduleFrameDeadline(after delay: TimeInterval) {
        frameGeneration &+= 1
        let generation = frameGeneration
        let deadline = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isStopped, self.frameDeadline != nil, self.frameGeneration == generation else { return }
                guard let started = self.frameStartedUptime else {
                    self.frameDeadline = nil
                    return
                }
                let remaining = self.frameTimeout - (ProcessInfo.processInfo.systemUptime - started)
                if remaining > 0.005 {
                    self.scheduleFrameDeadline(after: remaining)
                    return
                }
                self.frameDeadline = nil
                self.finish("Truncated frame.")
            }
        }
        frameDeadline = deadline
        // Once a peer begins a frame it must finish promptly, even if it leaves TLS open.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: deadline)
    }

    private func publish(_ state: DeskLinkState) {
        stateObserver?(state)
        guard !isStopped else { return }
        onState?(state)
    }

    private func finish(_ reason: String) {
        guard !isStopped else { return }
        isStopped = true
        isReady = false
        waitingFailure = nil
        deadline?.cancel()
        deadline = nil
        frameStartedUptime = nil
        frameDeadline?.cancel()
        frameDeadline = nil
        idleDeadline?.cancel()
        idleDeadline = nil
        messageDecodeTask?.cancel()
        messageDecodeTask = nil
        cancelSlot.replace(with: nil)
        connection.stateUpdateHandler = nil
        connection.cancel()
        pendingBytes = 0
        screenPendingByDisplay.removeAll()
        let observer = stateObserver
        let callback = onState
        stateObserver = nil
        onState = nil
        onMessage = nil
        observer?(.disconnected(reason))
        callback?(.disconnected(reason))
    }
}

/// Fixed, privacy-safe guidance for a failed connection. A TLS failure alone does not prove
/// that the saved key is wrong; it can also reflect an interrupted security handshake.
enum ConnectionProblem: Equatable {
    case nameResolution, refused, networkUnavailable, timedOut, localNetworkDenied, notPermitted
    case secureHandshake, other

    init(_ error: NWError) {
        switch error {
        case .dns(ListenerProblem.dnsPolicyDenied): self = .localNetworkDenied
        case .dns: self = .nameResolution
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: self = .refused
            case .ENETDOWN, .ENETUNREACH, .EHOSTDOWN, .EHOSTUNREACH, .ENETRESET:
                self = .networkUnavailable
            case .ETIMEDOUT: self = .timedOut
            case .EACCES, .EPERM: self = .notPermitted
            default: self = .other
            }
        case .tls: self = .secureHandshake
        // Other Network.framework error families, including Wi-Fi Aware on newer SDKs,
        // use the generic guidance for the TCP and Bonjour routes VisionDesk supports.
        default: self = .other
        }
    }

    var message: String {
        switch self {
        case .nameResolution:
            return "Could not find this Mac's network address. Refresh Nearby Macs, or check the saved address and VPN connection."
        case .refused:
            return "The Mac is not accepting connections. Open VisionDesk on the Mac and start sharing, then try again."
        case .networkUnavailable:
            return "The Mac's network is unreachable. Connect both devices to the same network or your private VPN, then try again."
        case .timedOut:
            return "The Mac did not respond in time. Check that it is awake, sharing, and reachable on your network or private VPN."
        case .localNetworkDenied:
            return "Local network access is denied. Allow VisionDesk in Settings → Privacy & Security → Local Network, then try again."
        case .notPermitted:
            return "The system blocked the network connection. Check VisionDesk's Local Network permission and your firewall or VPN policy."
        case .secureHandshake:
            return "The secure connection could not be established. Check that both apps are up to date and use the same pairing key, then try again."
        case .other:
            return "The connection failed. Check that the Mac is awake and sharing and that both devices can reach each other, then try again."
        }
    }
}

/// Thread-safe one-shot cancellation slot so `@MainActor` owners can release active
/// `Network.framework` or `DispatchSource` resources in `deinit` without firing callbacks.
final class CancelSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?

    func replace(with action: (() -> Void)?) {
        lock.lock()
        self.action = action
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let pending = action
        action = nil
        lock.unlock()
        pending?()
    }
}
