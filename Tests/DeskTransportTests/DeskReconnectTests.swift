import DeskCore
import Foundation
import Network
@testable import DeskTransport
import XCTest

/// Reconnect-mode behavior for an unattended Mac.
///
/// The requirement these cover is narrow and worth stating: a listener that
/// outlives one authenticated session, so a headset this Mac already remembers
/// can come back on its own, over whatever network path the owner already has.
/// Nothing here opens a relay, forwards a port, or touches a VPN, and none of it
/// changes how a peer is authenticated — the same PSK TLS handshake is still the
/// only way in, which the wrong-key case below asserts directly.
@MainActor
final class DeskReconnectTests: XCTestCase {
    func testFullStalledHandshakeSlotsExpireAndAllowRememberedReconnect() async throws {
        let key = PairingKey.generate()
        let server = DeskServer(handshakeTimeout: 0.4)
        var hosts: [DeskConnection] = []
        server.onConnection = { hosts.append($0) }
        try server.startLoopback(key: key, allowReconnect: true)
        defer { server.stop() }
        let endpoint = try await endpoint(for: server)
        // Loopback bypasses per-source admission, reproducing globally occupied
        // slots without adding IP aliases or changing this Mac's networking.
        let stalled = (0..<4).map { _ in NWConnection(to: endpoint, using: .tcp) }
        defer { stalled.forEach { $0.cancel() } }
        stalled.forEach { $0.start(queue: .main) }
        try await waitUntil { server.pendingHandshakeCount == 4 }
        try await waitUntil { server.pendingHandshakeCount == 0 }
        let valid = DeskConnection(endpoint: endpoint, key: key)
        defer { valid.cancel() }
        valid.start()
        try await waitUntil { hosts.count == 1 }
        XCTAssertEqual(server.pendingHandshakeCount, 0)
        // Arriving traffic cannot evict the authenticated session.
        let interloper = NWConnection(to: endpoint, using: .tcp)
        interloper.start(queue: .main)
        defer { interloper.cancel() }
        XCTAssertTrue(valid.send(DeskMessage(kind: "heartbeat")))
        valid.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)
        let reconnect = DeskConnection(endpoint: endpoint, key: key)
        defer { reconnect.cancel() }
        reconnect.start()
        try await waitUntil { hosts.count == 2 }
    }

    func testNewArrivalsCannotEvictAnAdmittedTLSHandshakeBeforeItsDeadline() async throws {
        let key = PairingKey.generate()
        let server = DeskServer(handshakeTimeout: 6)
        var hosts: [DeskConnection] = []
        var heartbeats = 0
        var hostClosed = false
        server.onConnection = { channel in
            hosts.append(channel)
            channel.onMessage = { if $0.kind == "heartbeat" { heartbeats += 1 } }
            channel.onState = { if case .disconnected = $0 { hostClosed = true } }
        }
        try server.startLoopback(key: key, allowReconnect: true)
        defer { server.stop() }
        let endpoint = try await endpoint(for: server)
        let stalled = (0..<3).map { _ in NWConnection(to: endpoint, using: .tcp) }
        defer { stalled.forEach { $0.cancel() } }
        stalled.forEach { $0.start(queue: .main) }
        try await waitUntil { server.pendingHandshakeCount == 3 }

        // The fourth admission is a real PSK-TLS client. A TCP-only loopback relay
        // holds its first bytes, simulating slow network progress without replacing
        // production TLS or adding IP aliases. It never interprets or logs TLS data.
        let relay = try DelayedLoopbackTLSRelay(destination: endpoint)
        defer { relay.stop() }
        try await waitUntil { relay.port != nil }
        let client = DeskConnection(endpoint: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(relay.port)), key: key)
        defer { client.cancel() }
        var clientReady = false
        var clientClosed = false
        client.onState = {
            if case .ready = $0 { clientReady = true }
            if case .disconnected = $0 { clientClosed = true }
        }
        client.start()
        try await waitUntil { server.pendingHandshakeCount == 4 && relay.hasHeldClientBytes }
        try await Task.sleep(nanoseconds: 1_100_000_000)

        // Four new arrivals used to rotate all four original admissions once
        // their one-second residency elapsed, including the still-valid client.
        var arrivals: [NWConnection] = []
        defer { arrivals.forEach { $0.cancel() } }
        for _ in 0..<6 {
            let arrival = NWConnection(to: endpoint, using: .tcp)
            arrivals.append(arrival)
            arrival.start(queue: .main)
            try await Task.sleep(nanoseconds: 40_000_000)
            XCTAssertLessThanOrEqual(server.pendingHandshakeCount, 4)
        }
        XCTAssertEqual(server.pendingHandshakeCount, 4)
        relay.releaseClientBytes()
        try await waitUntil { clientReady || clientClosed || relay.isStopped }
        XCTAssertTrue(clientReady, "An admitted legitimate client keeps its full six-second TLS deadline despite later unauthenticated arrivals.")
        XCTAssertFalse(clientClosed)
        XCTAssertFalse(relay.isStopped, "The server must not close the admitted handshake before its deadline.")
        guard clientReady else { return }
        try await waitUntil { hosts.count == 1 }
        XCTAssertEqual(server.pendingHandshakeCount, 0, "Authentication retires the other stalled admissions.")

        let interloper = NWConnection(to: endpoint, using: .tcp)
        interloper.start(queue: .main)
        defer { interloper.cancel() }
        XCTAssertTrue(client.send(DeskMessage(kind: "heartbeat")))
        try await waitUntil { heartbeats == 1 }
        XCTAssertEqual(hosts.count, 1)
        XCTAssertFalse(hostClosed, "Unauthenticated traffic cannot displace the authenticated session.")
        client.cancel()
        try await waitUntil { hostClosed }
        let returning = DeskConnection(endpoint: endpoint, key: key)
        defer { returning.cancel() }
        returning.start()
        try await waitUntil { hosts.count == 2 }
    }

    func testClientSurvivesSilentMacWhileItKeepsSendingHeartbeats() async throws {
        let key = PairingKey.generate()
        let server = DeskServer(handshakeTimeout: 1, idleTimeout: 1)
        defer { server.stop() }
        var host: DeskConnection?
        server.onConnection = { host = $0 }
        try server.startLoopback(key: key, allowReconnect: true)
        let client = DeskConnection(endpoint: try await endpoint(for: server), key: key)
        defer { client.cancel() }
        var closed = false
        client.onState = { if case .disconnected = $0 { closed = true } }
        client.start()
        try await waitUntil { host != nil }
        // Longer than the old symmetric 10-second deadline. No video or status
        // leaves the host; only the client's production-direction heartbeat runs.
        for _ in 0..<36 {
            XCTAssertTrue(client.send(DeskMessage(kind: "heartbeat")))
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        XCTAssertFalse(closed, "A paused screen must not drop a healthy client connection.")
    }

    func testAuthenticatedSilentPeerExpiresAndTheRememberedHeadsetCanReconnect() async throws {
        let key = PairingKey.generate()
        let server = DeskServer(handshakeTimeout: 1, idleTimeout: 0.2)
        defer { server.stop() }
        var hosts: [DeskConnection] = []
        server.onConnection = { hosts.append($0) }
        try server.startLoopback(key: key, allowReconnect: true)
        let endpoint = try await endpoint(for: server)
        let first = DeskConnection(endpoint: endpoint, key: key)
        defer { first.cancel() }
        var closed = false
        first.onState = { if case .disconnected = $0 { closed = true } }
        first.start()
        try await waitUntil { hosts.count == 1 }
        try await waitUntil { closed }
        XCTAssertNotNil(server.port, "The listener survives an idle session.")
        let second = DeskConnection(endpoint: endpoint, key: key)
        defer { second.cancel() }
        second.start()
        try await waitUntil { hosts.count == 2 }
    }

    func testCompletedHeartbeatsResetTheIdleDeadline() async throws {
        let key = PairingKey.generate()
        let server = DeskServer(handshakeTimeout: 1, idleTimeout: 0.2)
        defer { server.stop() }
        var host: DeskConnection?
        var messages = 0, closed = false
        server.onConnection = { channel in
            host = channel
            channel.onMessage = { _ in messages += 1 }
            channel.onState = { if case .disconnected = $0 { closed = true } }
        }
        try server.startLoopback(key: key, allowReconnect: true)
        let client = DeskConnection(endpoint: try await endpoint(for: server), key: key)
        defer { client.cancel() }
        client.start()
        try await waitUntil { host != nil }
        for _ in 0..<8 {
            XCTAssertTrue(client.send(DeskMessage(kind: "heartbeat")))
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(messages, 8)
        XCTAssertFalse(closed, "Active heartbeats keep a session alive past the idle interval.")
        try await waitUntil { closed }
    }

    func testReconnectModeKeepsItsPortBoundAcrossSessions() async throws {
        let key = PairingKey.generate()
        let server = DeskServer()
        defer { server.stop() }
        var hosts: [DeskConnection] = []
        var statuses: [String] = []
        server.onConnection = { hosts.append($0) }
        server.onStatus = { statuses.append($0) }
        try server.startLoopback(key: key, allowReconnect: true)
        let endpoint = try await endpoint(for: server)
        let boundPort = try XCTUnwrap(server.port)

        let first = DeskConnection(endpoint: endpoint, key: key)
        first.start()
        try await waitUntil { hosts.count == 1 }
        XCTAssertEqual(server.port, boundPort, "A remembered session must not consume its listener.")

        var firstClosed = false
        hosts[0].onState = { if case .disconnected = $0 { firstClosed = true } }
        first.cancel()
        try await waitUntil { firstClosed }
        XCTAssertEqual(server.port, boundPort, "The same port must still be listening after a session ends.")
        XCTAssertTrue(statuses.contains("Disconnected. Waiting for the remembered Vision Pro to reconnect."))

        let second = DeskConnection(endpoint: endpoint, key: key)
        defer { second.cancel() }
        second.start()
        try await waitUntil { hosts.count == 2 }
        XCTAssertEqual(server.port, boundPort)
        XCTAssertFalse(hosts[1] === hosts[0])
    }

    func testReconnectModeRefusesASecondDeviceWhileOneIsActive() async throws {
        let key = PairingKey.generate()
        let server = DeskServer()
        defer { server.stop() }
        var accepted = 0
        var host: DeskConnection?
        var hostClosed = false
        server.onConnection = { connection in
            accepted += 1
            host = connection
            connection.onState = { if case .disconnected = $0 { hostClosed = true } }
        }
        try server.startLoopback(key: key, allowReconnect: true)
        let endpoint = try await endpoint(for: server)

        let first = DeskConnection(endpoint: endpoint, key: key)
        first.start()
        try await waitUntil { accepted == 1 }
        XCTAssertNotNil(host)

        // Holding the right key is not enough while a session is already up.
        let second = DeskConnection(endpoint: endpoint, key: key)
        defer { second.cancel() }
        var secondReady = false
        var secondClosed = false
        second.onState = {
            if case .ready = $0 { secondReady = true }
            if case .disconnected = $0 { secondClosed = true }
        }
        second.start()
        try await waitUntil(timeout: 12) { secondClosed }
        XCTAssertFalse(secondReady)
        XCTAssertEqual(accepted, 1)
        XCTAssertNotNil(server.port)

        first.cancel()
        try await waitUntil { hostClosed }
        let returning = DeskConnection(endpoint: endpoint, key: key)
        defer { returning.cancel() }
        returning.start()
        try await waitUntil { accepted == 2 }
    }

    func testReconnectModeRejectsTheWrongKeyAndStaysAvailable() async throws {
        let key = PairingKey.generate()
        let server = DeskServer()
        defer { server.stop() }
        var accepted = 0
        server.onConnection = { _ in accepted += 1 }
        try server.startLoopback(key: key, allowReconnect: true)
        let endpoint = try await endpoint(for: server)
        let boundPort = try XCTUnwrap(server.port)

        let wrong = DeskConnection(endpoint: endpoint, key: PairingKey.generate())
        defer { wrong.cancel() }
        var wrongReady = false
        var wrongClosed = false
        wrong.onState = {
            if case .ready = $0 { wrongReady = true }
            if case .disconnected = $0 { wrongClosed = true }
        }
        wrong.start()
        try await waitUntil(timeout: 12) { wrongClosed }
        XCTAssertFalse(wrongReady)
        XCTAssertEqual(accepted, 0)
        XCTAssertEqual(server.port, boundPort, "A refused handshake must not cost the listener.")

        let right = DeskConnection(endpoint: endpoint, key: key)
        defer { right.cancel() }
        right.start()
        try await waitUntil { accepted == 1 }
        XCTAssertEqual(server.port, boundPort)
    }

    func testReconnectModeStillBoundsPendingHandshakesAndRecoversAfterTimeout() async throws {
        let key = PairingKey.generate()
        let server = DeskServer(handshakeTimeout: 0.8)
        defer { server.stop() }
        var accepted = 0
        server.onConnection = { _ in accepted += 1 }
        try server.startLoopback(key: key, allowReconnect: true)
        let endpoint = try await endpoint(for: server)
        let boundPort = try XCTUnwrap(server.port)
        var rawClients: [NWConnection] = []
        var closed: Set<Int> = []
        defer { rawClients.forEach { $0.cancel() } }
        func addUnresponsiveClient(_ index: Int) {
            let raw = NWConnection(to: endpoint, using: .tcp)
            rawClients.append(raw)
            raw.start(queue: .main)
            raw.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
                MainActor.assumeIsolated {
                    if complete || error != nil { closed.insert(index) }
                }
            }
        }
        for index in 0..<4 { addUnresponsiveClient(index) }
        try await waitUntil { server.pendingHandshakeCount == 4 }
        addUnresponsiveClient(4)
        try await waitUntil { closed.contains(4) }
        XCTAssertEqual(server.pendingHandshakeCount, 4, "The four-handshake cap still applies in reconnect mode.")
        XCTAssertTrue(closed.isDisjoint(with: Set(0..<4)))
        try await waitUntil { closed.count == 5 && server.pendingHandshakeCount == 0 }
        XCTAssertEqual(accepted, 0)
        XCTAssertEqual(server.port, boundPort)

        let right = DeskConnection(endpoint: endpoint, key: key)
        defer { right.cancel() }
        right.start()
        try await waitUntil { accepted == 1 }
        XCTAssertEqual(server.port, boundPort)
    }

    func testDefaultModeStillConsumesItsListenerAfterAuthentication() async throws {
        let key = PairingKey.generate()
        let server = DeskServer()
        defer { server.stop() }
        var host: DeskConnection?
        var statuses: [String] = []
        server.onConnection = { host = $0 }
        server.onStatus = { statuses.append($0) }
        try server.startLoopback(key: key)
        let endpoint = try await endpoint(for: server)
        let client = DeskConnection(endpoint: endpoint, key: key)
        defer { client.cancel() }
        client.start()
        try await waitUntil { host != nil }
        XCTAssertNil(server.port, "One-session pairing keeps its current ephemeral behavior.")

        var closed = false
        host?.onState = { if case .disconnected = $0 { closed = true } }
        client.cancel()
        try await waitUntil { closed }
        XCTAssertNil(server.port)
        XCTAssertTrue(statuses.contains("Disconnected. Start pairing to reconnect."))
        XCTAssertFalse(statuses.contains("Available for the remembered Vision Pro to connect."))
    }

    func testStopCancelsTheSessionAndInvalidatesCallbacks() async throws {
        let key = PairingKey.generate()
        let server = DeskServer()
        var host: DeskConnection?
        var statuses: [String] = []
        server.onConnection = { host = $0 }
        server.onStatus = { statuses.append($0) }
        server.onStopped = { _ in XCTFail("A deliberate stop is not a listener failure.") }
        try server.startLoopback(key: key, allowReconnect: true)
        let endpoint = try await endpoint(for: server)
        let client = DeskConnection(endpoint: endpoint, key: key)
        defer { client.cancel() }
        client.start()
        try await waitUntil { host != nil }

        var hostClosed = false
        host?.onState = { if case .disconnected = $0 { hostClosed = true } }
        server.stop()
        try await waitUntil { hostClosed }
        XCTAssertNil(server.port)
        XCTAssertEqual(statuses.last, "Stopped.")
        XCTAssertNil(server.onConnection)
        XCTAssertNil(server.onStatus)
        XCTAssertNil(server.onStopped)

        let delivered = statuses.count
        server.stop()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(statuses.count, delivered, "A stopped server cannot deliver anything more.")
    }

    /// The only case here that leaves loopback, because pinning a port is exactly
    /// what a remote headset needs in order to dial this Mac at all.
    func testPinnedPortIsHonoredAndPortZeroIsRejected() async throws {
        let server = DeskServer()
        defer { server.stop() }
        var accepted = false
        var failure: String?
        server.onConnection = { _ in accepted = true }
        server.onStopped = { failure = $0 }

        XCTAssertThrowsError(try server.start(key: PairingKey.generate(), name: "VisionDesk Test", port: 0)) { error in
            XCTAssertEqual(error as? DeskServerError, .invalidPort)
            XCTAssertNotNil((error as? DeskServerError)?.errorDescription)
        }
        XCTAssertNil(server.port, "A rejected argument must not start anything.")
        XCTAssertNotNil(server.onConnection, "A rejected argument must not tear the server down either.")

        // Borrow a free port from the system, release it, then pin it.
        let probe = try NWListener(using: .tcp, on: .any)
        probe.newConnectionHandler = { $0.cancel() }
        probe.start(queue: .main)
        try await waitUntil { (probe.port?.rawValue ?? 0) > 0 }
        let pinned = try XCTUnwrap(probe.port?.rawValue)
        probe.cancel()

        let key = PairingKey.generate()
        try server.start(key: key, name: "VisionDesk Test \(UUID().uuidString)", port: pinned, allowReconnect: true, bindHost: "127.0.0.1")
        try await waitUntil(timeout: 12) { server.port != nil || failure != nil }
        XCTAssertNil(failure)
        XCTAssertEqual(server.port, pinned, "A pinned port is the address a remote headset dials.")

        let client = DeskConnection(endpoint: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: pinned))), key: key)
        defer { client.cancel() }
        client.start()
        try await waitUntil(timeout: 12) { accepted }
        XCTAssertEqual(server.port, pinned)
    }

    func testStopDoesNotClearCallbacksInstalledByReentrantStart() async throws {
        let key = PairingKey.generate()
        let server = DeskServer()
        defer { server.stop() }
        try server.startLoopback(key: key)
        try await waitUntil { server.port != nil }

        var restarted = false
        server.onStatus = { status in
            guard status == "Stopped.", !restarted else { return }
            restarted = true
            try? server.startLoopback(key: key)
            server.onConnection = { _ in }
            server.onStatus = { _ in }
            server.onStopped = { _ in }
        }
        server.stop()
        XCTAssertTrue(restarted)
        XCTAssertNotNil(server.onConnection)
        XCTAssertNotNil(server.onStatus)
        XCTAssertNotNil(server.onStopped)
        try await waitUntil { server.port != nil }
    }

    func testInvalidBindHostIsRejectedWithoutDisturbingRunningServer() async throws {
        XCTAssertEqual(DeskServer.canonicalBindHost("127.0.0.1"), "127.0.0.1")
        XCTAssertEqual(DeskServer.canonicalBindHost("[::1]"), "::1")
        XCTAssertEqual(DeskServer.canonicalBindHost("[FD7A:115C:A1E0:0::1]"), "fd7a:115c:a1e0::1")

        let key = PairingKey.generate()
        let server = DeskServer()
        defer { server.stop() }
        server.onConnection = { _ in }
        try server.startLoopback(key: key)
        try await waitUntil { server.port != nil }
        let originalPort = server.port

        for bad in ["", "   ", "0.0.0.0", "::", "[::]", "::ffff:0.0.0.0", "not a host",
                    "example.com", "localhost", "127.0.0.1:58271", "fe80::1%en0"] {
            XCTAssertNil(DeskServer.canonicalBindHost(bad), bad)
            XCTAssertThrowsError(try server.start(key: key, name: "VisionDesk Test", bindHost: bad), bad) { error in
                XCTAssertEqual(error as? DeskServerError, .invalidBindHost, bad)
                XCTAssertNotNil((error as? DeskServerError)?.errorDescription, bad)
            }
            XCTAssertEqual(server.port, originalPort, "Rejected bindHost \(bad) must not stop the running server")
            XCTAssertNotNil(server.onConnection, bad)
        }
    }

    private func endpoint(for server: DeskServer) async throws -> NWEndpoint {
        try await waitUntil { server.port != nil }
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: XCTUnwrap(server.port)))
        return .hostPort(host: "127.0.0.1", port: port)
    }

    private func waitUntil(timeout: TimeInterval = 6, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(Int64(timeout * 1_000))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for a local transport event.", file: file, line: line)
                throw WaitError.timeout
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private enum WaitError: Error { case timeout }
}

/// One disposable TCP tunnel that delays only the client's first TLS bytes.
/// All endpoints bind loopback, buffers are bounded, and no TLS content is inspected.
@MainActor
private final class DelayedLoopbackTLSRelay {
    private let listener: NWListener
    private let destination: NWEndpoint
    private var downstream: NWConnection?
    private var upstream: NWConnection?
    private var heldClientBytes: Data?
    private var stopped = false
    var isStopped: Bool { stopped }
    private(set) var port: NWEndpoint.Port?
    var hasHeldClientBytes: Bool { heldClientBytes != nil }

    init(destination: NWEndpoint) throws {
        self.destination = destination
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                if case .ready = state { self.port = self.listener.port }
            }
        }
        listener.newConnectionHandler = { [weak self] incoming in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.downstream == nil else { incoming.cancel(); return }
                self.downstream = incoming
                let outgoing = NWConnection(to: self.destination, using: .tcp)
                self.upstream = outgoing
                incoming.start(queue: .main)
                outgoing.start(queue: .main)
                self.forward(from: outgoing, to: incoming)
                incoming.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
                    MainActor.assumeIsolated {
                        guard let self, !self.stopped else { return }
                        guard error == nil, !complete, let data, !data.isEmpty else { self.stop(); return }
                        self.heldClientBytes = data
                    }
                }
            }
        }
        listener.start(queue: .main)
    }

    func releaseClientBytes() {
        guard !stopped, let bytes = heldClientBytes, let upstream, let downstream else { return }
        heldClientBytes = nil
        upstream.send(content: bytes, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                guard error == nil else { self.stop(); return }
                self.forward(from: downstream, to: upstream)
            }
        })
    }

    private func forward(from source: NWConnection, to target: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                guard error == nil, !complete, let data, !data.isEmpty else { self.stop(); return }
                target.send(content: data, completion: .contentProcessed { [weak self] error in
                    MainActor.assumeIsolated {
                        guard let self, !self.stopped else { return }
                        guard error == nil else { self.stop(); return }
                        self.forward(from: source, to: target)
                    }
                })
            }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        heldClientBytes = nil
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        downstream?.cancel()
        upstream?.cancel()
    }
}
