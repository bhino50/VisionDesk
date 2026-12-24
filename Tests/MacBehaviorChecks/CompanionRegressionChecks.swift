import AppKit
import Combine
import DeskCore
import DeskTransport
import Foundation

/// Uses in-memory credentials, unstarted links and fake app launches. No event
/// reaches the Mac, and every capture provider exits before creating a stream.
@MainActor
func runCompanionRegressionChecks(_ runner: CheckRunner) async {
    let available = HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false)
    func link() -> DeskConnection {
        DeskConnection(endpoint: .hostPort(host: "127.0.0.1", port: 1), key: PairingKey.generate())
    }

    await runner.check("Losing Accessibility stops active input without waiting for the next gesture") {
        var trusted = true
        let host = CompanionModel(saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, screenCaptureAccess: { true },
            controlAccess: InputPermissionCache(isTrusted: { trusted }, canPostEvents: { true }))
        host.sharing = true
        host.attach(link())
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        runner.expect(host.controlEnabled, "control starts with permission")
        trusted = false
        host.refreshControlPermission()
        runner.expect(!host.controlEnabled && !host.inputPermission, "a permission check releases input immediately")
        runner.expect(host.connected && host.sharing, "viewing continues")
        runner.expectEqual(host.lastHeadsetNotice, HeadsetNotice.controlNeedsAccessibility, "the wearer sees the reason")
        trusted = true
        host.receive(DeskMessage(kind: "heartbeat"))
        runner.expect(!host.controlEnabled, "a heartbeat does not silently restore control")
        host.testMode = true
        trusted = false
        host.enableInput()
        host.refreshControlPermission()
        runner.expect(host.controlEnabled, "diagnostics still count gestures without posting input")
        host.stop()
    }

    await runner.check("An old connection cannot stop input after a reconnect") {
        let host = CompanionModel(saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        let old = link()
        host.attach(old)
        let lateDelivery = old.onMessage
        host.attach(link())
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        lateDelivery?(DeskMessage(kind: "stop"))
        runner.expect(host.controlEnabled && !host.peerPausedControl, "a retired link cannot mutate the new session")
        host.stop()
    }

    await runner.check("Stopping and resuming input cancels an earlier delayed Dock placement") {
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        var completion: (@MainActor (pid_t?) -> Void)?
        var routes = 0
        let launcher = DockAppLauncher(discover: { [finder] }, open: { _, done in completion = done },
            route: { _, _, _, _, done in routes += 1; done(true) })
        guard let appID = launcher.catalog().first?.id else { runner.expect(false, "Finder fixture exists"); return }
        let displayID = CGMainDisplayID()
        let host = CompanionModel(saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(displayID)] },
            liveSession: { available }, screenCaptureAccess: { true }, controlAccess: controlAccess(true),
            dockAppLauncher: launcher)
        host.attach(link())
        host.receive(DeskMessage(kind: "capabilities", videoCodec: "h264", dockLauncher: true))
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        host.receive(DeskMessage(kind: "launchApp", displayID: displayID, appID: appID, appRequestID: UUID().uuidString))
        runner.expect(completion != nil, "the synthetic app launch is pending")
        host.revoke()
        host.enableInput()
        completion?(123)
        runner.expectEqual(routes, 0, "the earlier request cannot move a window under a new control grant")
        host.stop()
    }

    await runner.check("Nearby and remote pairings never display each other's credentials or feedback") {
        let remote = RemoteStorageRecorder(key: PairingKey.generate())
        let nearby = RemoteStorageRecorder(key: PairingKey.generate())
        let host = CompanionModel(loadLANKey: nearby.load, saveLANConfiguration: { _ in },
            localAddresses: checkLocalAddresses, loadRemoteKey: remote.load, saveRemoteConfiguration: remote.saveConfiguration,
            contentProvider: { throw CheckError.preparationAbandoned }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, screenCaptureAccess: { true }, controlAccess: controlAccess(false))
        host.showPairingKey()
        runner.expect(!host.pairingKey.isEmpty, "nearby pairing is visible")
        let change = host.configureRemoteAccess(address: "100.64.0.1", allowControl: false, keepAwake: true)
        runner.expectEqual(change, .restarted, "switch to the remembered remote address")
        runner.expect(host.pairingKey.isEmpty && host.pairingKeyHidesAt == nil, "no nearby key is labeled as a VPN key")
        host.useNearbyConnection()
        runner.expect(host.remoteFeedback == nil, "the panel does not claim VPN access is active after switching back")
        host.showPairingKey()
        host.receiveSessionNotice(.locked)
        runner.expect(host.pairingKey.isEmpty, "locking the Mac ends the key reveal")
        host.stop()
    }

    await runner.check("Forgetting inactive VPN pairing leaves nearby sharing alone") {
        let remote = RemoteStorageRecorder(key: PairingKey.generate())
        let lan = LANHostConfiguration(enabled: true, allowControl: false)
        let host = CompanionModel(lanConfiguration: lan, saveLANConfiguration: { _ in },
            deleteRemoteKey: remote.delete, saveRemoteConfiguration: remote.saveConfiguration,
            inventory: { [syntheticDisplay(1)] }, liveSession: { available },
            screenCaptureAccess: { true }, controlAccess: controlAccess(false))
        host.sharing = true
        host.attach(link())
        host.disableRemoteAccess()
        runner.expect(host.sharing && host.connected && host.lanConfiguration == lan, "nearby session and availability survive")
        runner.expect(remote.key == nil, "only the VPN key was forgotten")
        host.stop()
    }

    await runner.check("Losing the last selected display waits for that display, not an unlock") {
        var inventory = [syntheticDisplay(1), syntheticDisplay(2)]
        let host = CompanionModel(selectedDisplayIDs: [2], loadLANKey: { PairingKey.generate() },
            saveLANConfiguration: { _ in }, contentProvider: { throw CheckError.preparationAbandoned },
            inventory: { inventory }, liveSession: { available },
            screenCaptureAccess: { true }, controlAccess: controlAccess(false))
        host.start()
        host.receiveSessionNotice(.didWake)
        runner.expect(!host.restartPending, "a redundant wake does not schedule a second start during preparation")
        inventory.removeLast()
        host.displayConfigurationChanged()
        runner.expectEqual(host.status, host.displaySelectionUnavailableStatus, "the unavailable screen is identified")
        runner.expect(host.autoRecoveryArmed && !host.restartPending && host.displays.isEmpty, "no other display is substituted")
        inventory.append(syntheticDisplay(2))
        host.displayConfigurationChanged()
        runner.expect(host.restartPending, "replugging the selected screen schedules recovery")
        host.stop()
    }

    await runner.check("A remote owner Stop survives relaunch without losing the configured workstation") {
        let suite = "VisionDesk.StopChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var loads = 0
        let key = PairingKey.generate()
        @MainActor func host(_ configuration: RemoteHostConfiguration) -> CompanionModel {
            CompanionModel(remoteConfiguration: configuration, localAddresses: checkLocalAddresses,
                           loadRemoteKey: { loads += 1; return key },
                           saveRemoteConfiguration: { $0.save(to: defaults) },
                           contentProvider: { throw CheckError.preparationAbandoned },
                           inventory: { [syntheticDisplay(1)] }, liveSession: { available },
                           screenCaptureAccess: { true }, controlAccess: controlAccess(false))
        }
        let original = host(checkRemoteConfiguration)
        original.sharing = true
        original.stopSharingByOwner()
        let relaunched = host(.load(from: defaults))
        relaunched.startSavedHosting()
        relaunched.receiveSessionNotice(.didWake)
        relaunched.selfHealRemoteHosting()
        runner.expect(!relaunched.canStopSharing && loads == 0, "launch and wake remain stopped before reading the key")
        runner.expectEqual(relaunched.remoteConfiguration.address, checkRemoteConfiguration.address, "VPN settings survive")
        let change = relaunched.configureRemoteAccess(address: "100.64.0.77", allowControl: false, keepAwake: true)
        runner.expectEqual(change, .savedWhileStopped, "an address edit records the user's change without resuming capture")
        runner.expect(!relaunched.busy && !relaunched.restartPending, "the edited address waits for Start Sharing")
        loads = 0
        relaunched.start()
        runner.expect(relaunched.busy && loads == 1, "Start Sharing resumes the saved host")
        runner.expect(!RemoteHostConfiguration.load(from: defaults).sharingPaused, "a manual restart clears the saved Stop")
        relaunched.stop()
    }

    await runner.check("Stop Sharing saved by the 0.5 releases survives the update and one explicit Start") {
        let suite = "VisionDesk.LegacyStopChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        checkRemoteConfiguration.save(to: defaults)
        defaults.removeObject(forKey: "remote.sharingPaused")
        defaults.set(true, forKey: "remote.sharingStopped")
        var configuration = RemoteHostConfiguration.load(from: defaults)
        runner.expect(configuration.sharingPaused, "an update must not resume sharing the owner stopped")
        configuration.save(to: defaults)
        runner.expect(RemoteHostConfiguration.load(from: defaults).sharingPaused, "saving other settings keeps the Stop")
        configuration.sharingPaused = false
        configuration.save(to: defaults)
        runner.expect(!RemoteHostConfiguration.load(from: defaults).sharingPaused, "an explicit Start is not undone by the old value")
    }

    await runner.check("Capture geometry respects the receiver budget for rotated ultrawide screens") {
        let standard = try DisplayCapture.dimensions(pixelWidth: 3840, displayWidth: 1920, displayHeight: 1080, video: true)
        runner.expect(standard.width == 1920 && standard.height == 1080, "standard landscape quality is unchanged")
        for video in [false, true] {
            for (width, height) in [(2160, 7680), (1440, 5120), (1080, 1920), (1920, 16000)] {
                let size = try DisplayCapture.dimensions(pixelWidth: width, displayWidth: width, displayHeight: height, video: video)
                runner.expect(size.width * size.height <= EncodedVideoFrame.maximumPixels, "no capture exceeds the decoder budget")
                runner.expect(size.height <= EncodedVideoFrame.maximumDimension, "the height cap also holds")
                runner.expectClose(Double(size.height) / Double(size.width), Double(height) / Double(width),
                                   "aspect ratio is retained within rounding", tolerance: 0.02)
                if video {
                    runner.expect(size.width.isMultiple(of: 2) && size.height.isMultiple(of: 2), "H.264 has even edges")
                    let macroblocks = ((size.width + 15) / 16) * ((size.height + 15) / 16)
                    runner.expect(macroblocks * 256 <= EncodedVideoFrame.maximumPixels, "SPS allocation includes macroblock padding")
                }
            }
        }
        do {
            _ = try DisplayCapture.dimensions(pixelWidth: 1920, displayWidth: 0, displayHeight: 1080, video: true)
            runner.expect(false, "a detached display's invalid geometry cannot enter the capture configuration")
        } catch let failure as CaptureFailure {
            runner.expectEqual(failure.disposition, .retry, "wait for ScreenCaptureKit to settle")
        }
    }

    await runner.check("Interrupted VPN key deletion cannot silently restore old pairing after relaunch") {
        let suite = "VisionDesk.VPNForgetChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = RemoteStorageRecorder(key: PairingKey.generate())
        let first = CompanionModel(remoteConfiguration: checkRemoteConfiguration,
            deleteRemoteKey: { throw CheckError.preparationAbandoned },
            saveRemoteConfiguration: { $0.save(to: defaults) }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, screenCaptureAccess: { true }, controlAccess: controlAccess(false))
        first.disableRemoteAccess()
        let restored = RemoteHostConfiguration.load(from: defaults)
        runner.expect(!restored.enabled && restored.forgetPending, "the pending removal survives relaunch")
        var reads = 0
        let reopened = CompanionModel(remoteConfiguration: restored, localAddresses: checkLocalAddresses,
            loadRemoteKey: { reads += 1; return storage.key }, saveRemoteKey: storage.save, deleteRemoteKey: storage.delete,
            saveRemoteConfiguration: { $0.save(to: defaults) },
            contentProvider: { throw CheckError.preparationAbandoned }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, screenCaptureAccess: { true }, controlAccess: controlAccess(false))
        let attempt = reopened.configureRemoteAccess(address: "100.64.0.1", allowControl: false, keepAwake: false)
        runner.expect(attempt == .refused && reads == 0 && !reopened.busy, "the old key is never reused")
        reopened.disableRemoteAccess()
        runner.expectEqual(RemoteHostConfiguration.load(from: defaults), .disabled, "retrying Forget completes deletion")
        runner.expect(storage.key == nil, "the old key has been deleted")
        let change = reopened.configureRemoteAccess(address: "100.64.0.1", allowControl: false, keepAwake: false)
        runner.expect(change == .restarted && storage.keySaves == 1, "the next Enable creates a fresh key")
        reopened.stop()
    }

    await runner.check("Guidance follows screen selection, permission, and the connected route") {
        var inventory: [DisplayInfo] = []
        var recordingAllowed = false
        let host = CompanionModel(saveLANConfiguration: { _ in }, saveRemoteConfiguration: { _ in },
            inventory: { inventory }, liveSession: { available },
            screenCaptureAccess: { recordingAllowed }, controlAccess: controlAccess(false))
        runner.expect(host.status.contains("Connect or wake"), "setup starts with no screens")
        inventory.append(syntheticDisplay(1))
        host.refreshInventory()
        runner.expect(host.status.contains("Allow Screen Recording"), "permission is the next step for a selected screen")
        recordingAllowed = true
        host.refreshInventory()
        runner.expect(host.status.contains("Start Sharing"), "the next action follows permission")
        host.sharing = true
        runner.expect(host.connectionSubtitle.contains("Nearby Macs"), "nearby discovery is offered while waiting")
        host.attach(link())
        runner.expect(host.connectionSubtitle.contains("Sharing 1 screen on your local network"), "pairing instructions end on attach")
        host.adoptRemoteConfiguration(checkRemoteConfiguration)
        runner.expect(host.connectionSubtitle.contains("Sharing 1 screen by address"), "connected VPN identifies the current route")
        host.stop()
    }

    await runner.check("Test gestures preserve saved host and headset pauses across reconnect and relaunch") {
        for byAddress in [false, true] {
            for ownerStop in [false, true] {
                let local = LANHostConfiguration(enabled: !byAddress, allowControl: true,
                                                 ownerPaused: ownerStop, peerPaused: !ownerStop)
                let remote = RemoteHostConfiguration(enabled: byAddress, address: checkRemoteConfiguration.address,
                    allowControl: true, keepAwake: false, ownerPaused: ownerStop, peerPaused: !ownerStop)
                var savedLocal = local
                var savedRemote = remote
                let key = PairingKey.generate()
                @MainActor func host() -> CompanionModel {
                    CompanionModel(lanConfiguration: savedLocal, loadLANKey: { key },
                                   saveLANConfiguration: { savedLocal = $0 },
                                   remoteConfiguration: savedRemote, localAddresses: checkLocalAddresses,
                                   loadRemoteKey: { key }, saveRemoteConfiguration: { savedRemote = $0 },
                                   contentProvider: { throw CheckError.preparationAbandoned },
                                   inventory: { [syntheticDisplay(1)] }, liveSession: { available },
                                   screenCaptureAccess: { true }, controlAccess: controlAccess(true))
                }
                let first = host()
                first.startSavedHosting()
                first.attach(link())
                first.receive(DeskMessage(kind: "heartbeat"))
                runner.expect(!first.controlEnabled, "the original pause was active")
                first.testMode = true
                first.enableInput()
                let enabled = first.headsetStatus("Testing")
                runner.expect(enabled.isValid && enabled.testMode == true && enabled.controlEnabled == true,
                              "the headset can distinguish a gesture test from Mac control")
                runner.expect(savedLocal == local && savedRemote == remote, "neither saved pause changes during testing")
                runner.expect(first.ownerPausedControl == ownerStop && first.peerPausedControl != ownerStop,
                              "the original real-input pauses are intact")
                first.attach(link())
                first.receive(DeskMessage(kind: "heartbeat"))
                runner.expect(!first.controlEnabled, "reconnect needs a fresh test grant")
                first.stop(manual: false)
                let second = host()
                second.startSavedHosting()
                second.attach(link())
                second.receive(DeskMessage(kind: "heartbeat"))
                runner.expect(!second.controlEnabled && !second.testMode, "a relaunch cannot turn a test into real control")
                second.stop()
            }
        }
    }

    await runner.check("Changing input mode releases active grants and reports both transitions") {
        let local = LANHostConfiguration(enabled: true, allowControl: true)
        let host = CompanionModel(lanConfiguration: local, saveLANConfiguration: { _ in },
            inventory: { [syntheticDisplay(1)] }, liveSession: { available },
            screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        host.attach(link())
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        runner.expect(host.controlEnabled, "real control was granted")
        host.testMode = true
        let entering = host.headsetStatus("Changed mode")
        runner.expect(entering.testMode == true && entering.controlEnabled == false && host.lanConfiguration.ownerPaused,
                      "starting diagnostics suspends the live real-control grant")
        host.enableInput()
        host.receive(DeskMessage(kind: "stop"))
        host.receive(DeskMessage(kind: "heartbeat"))
        runner.expect(!host.controlEnabled && host.lanConfiguration.peerPaused, "Stop remains effective in test mode")
        host.enableInput()
        host.testMode = false
        host.receive(DeskMessage(kind: "requestControl"))
        host.receive(DeskMessage(kind: "heartbeat"))
        let real = host.headsetStatus("Real mode")
        runner.expect(real.isValid && real.testMode == false && real.controlEnabled == false,
                      "leaving diagnostics announces that real control needs a fresh grant")
        host.enableInput()
        runner.expect(host.controlEnabled && !host.lanConfiguration.ownerPaused && !host.lanConfiguration.peerPaused,
                      "the owner's deliberate real-control action still works")
        host.stop()
    }

    await runner.check("Revealed pairing key suppresses frame caching and hiding or attaching clears cached frames") {
        let host = CompanionModel(saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, screenCaptureAccess: { true },
            keyReveal: PairingKeyReveal(onRequest: 5, firstPairing: 5))
        var delivered = 0
        let sub = host.imageDelivered.sink { _ in delivered += 1 }
        defer { sub.cancel() }
        host.deliverImage(syntheticJPEG(width: 8), displayID: 1)
        runner.expect(host.latestFrames[1] != nil, "frames cache while no pairing key is visible")
        host.revealPairingKey(PairingKey.generate(), for: 5)
        runner.expect(host.latestFrames.isEmpty, "revealing drops previously cached frames")
        host.deliverImage(syntheticJPEG(width: 8), displayID: 1)
        runner.expect(delivered == 2 && host.latestFrames.isEmpty, "frames delivered during reveal stay out of latestFrames while preserving liveness")
        host.hidePairingKey()
        host.deliverImage(syntheticJPEG(width: 8), displayID: 1)
        runner.expect(host.latestFrames[1] != nil, "frames cache again once hidden")
        host.pairingKey = "0000-0000"
        host.hidePairingKey()
        runner.expect(host.pairingKey.isEmpty && host.latestFrames.isEmpty, "hiding a visible key clears any cached frames")
        host.revealPairingKey(PairingKey.generate(), for: 5)
        host.deliverImage(syntheticJPEG(width: 8), displayID: 1)
        host.attach(link())
        runner.expect(host.pairingKey.isEmpty && host.latestFrames.isEmpty, "attaching hides the key and leaves no cached key frame")
        host.stop()
    }

    await runner.check("Offline shared display releases input without latching owner pause; unshared display latches it") {
        let offlineShared = UInt32.max
        let unshared = UInt32.max - 1
        let offlineDisplay = DisplayInfo(id: offlineShared, name: "Offline Display", width: 1_920, height: 1_080,
                                         originX: 0, originY: 0, pointWidth: 1_920, pointHeight: 1_080)
        var saved = LANHostConfiguration(enabled: true, allowControl: true)
        let host = CompanionModel(lanConfiguration: saved, saveLANConfiguration: { saved = $0 },
            inventory: { [offlineDisplay] }, liveSession: { available },
            screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        host.attach(link())
        host.testMode = true
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        runner.expect(host.controlEnabled && host.displays.contains { $0.id == offlineShared } && !InputOutput.isOnlineDisplay(offlineShared),
                      "fixture starts enabled on an offline shared display")
        host.receive(DeskMessage(kind: "input", displayID: offlineShared, x: 0.5, y: 0.5, action: "move"))
        runner.expect(!host.controlEnabled && !host.ownerPausedControl && !saved.ownerPaused,
                      "an offline shared display releases input without persisting an owner pause")
        runner.expect(!host.status.contains("exceeded its limits"), "status omits stale rate-limit wording")
        host.enableInput()
        host.receive(DeskMessage(kind: "input", displayID: unshared, x: 0.5, y: 0.5, action: "move"))
        runner.expect(!host.controlEnabled && host.ownerPausedControl && saved.ownerPaused,
                      "an unshared display still latches an owner pause")
        host.stop()
    }

    await runner.check("Correlated stop acknowledgements echo stopRequestID when negotiated, even when already stopped") {
        let host = CompanionModel(lanConfiguration: LANHostConfiguration(enabled: true),
            saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        let connection = link()
        host.attach(connection)
        let firstID = UUID().uuidString
        let secondID = UUID().uuidString
        host.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, stopAcknowledgements: true))
        runner.expect(!host.peerSupportsStopAcknowledgements, "failed send on unstarted channel does not mark stop acks negotiated")
        host.receive(DeskMessage(kind: "stop", stopRequestID: firstID))
        runner.expect(host.lastHeadsetStatus?.stopRequestID == nil && host.lastHeadsetStatus?.controlEnabled == false,
                      "unnegotiated peers receive no stopRequestID")
        host.peerSupportsStopAcknowledgements = true
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        host.receive(DeskMessage(kind: "stop", stopRequestID: firstID))
        runner.expectEqual(host.lastHeadsetStatus?.stopRequestID, firstID, "negotiated stop echoes its request ID")
        runner.expectEqual(host.lastHeadsetStatus?.controlEnabled, false, "stop reply confirms control is off")
        host.receive(DeskMessage(kind: "stop", stopRequestID: secondID))
        runner.expectEqual(host.lastHeadsetStatus?.stopRequestID, secondID, "already-stopped host still echoes stopRequestID")
        connection.onState?(.disconnected("Link lost"))
        runner.expect(!host.peerSupportsStopAcknowledgements, "persistent disconnect resets stop-ack negotiation")
        host.peerSupportsStopAcknowledgements = true
        host.stop()
        runner.expect(!host.peerSupportsStopAcknowledgements, "stop resets stop-ack negotiation")
    }

    await runner.check("Dropped apps catalog send does not populate the catalog cooldown cache and dockLauncher is deduplicated") {
        let clock = ManualClock()
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        var discovers = 0
        let launcher = DockAppLauncher(discover: { discovers += 1; return [finder] })
        let host = CompanionModel(saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] },
            liveSession: { available }, uptime: { clock.now }, dockAppLauncher: launcher)
        host.attach(link())
        host.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, dockLauncher: true))
        runner.expectEqual(discovers, 1, "initial dockLauncher capability reads the catalog once")
        host.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, dockLauncher: true))
        runner.expectEqual(discovers, 1, "repeated dockLauncher capability is ignored")
        host.receive(DeskMessage(kind: "requestApps"))
        runner.expectEqual(discovers, 2, "a dropped apps send does not populate the 1-second catalog cache")
        host.stop()
    }

    await runner.check("Screen selection rejects missing or duplicate display identities without mutating the saved set") {
        var identities: [UInt32: String] = [1: "u1", 2: "u2", 4: "u2"]
        var saves = 0
        let host = CompanionModel(selectedDisplayIDs: [1], saveDisplaySelection: { _ in saves += 1 },
            displayIdentity: { identities[$0] }, saveLANConfiguration: { _ in },
            inventory: { (1...4).map { syntheticDisplay(UInt32($0)) } }, liveSession: { available })
        host.setDisplayShared(3, shared: true)
        runner.expect(saves == 0 && host.displays.map(\.id) == [1] && host.status.contains("unique display ID"),
                      "missing UUID is refused without dropping selection")
        host.setDisplayShared(2, shared: true)
        runner.expect(saves == 0 && host.displays.map(\.id) == [1], "duplicate UUID is refused without dropping selection")
        identities[4] = "u4"
        host.setDisplayShared(2, shared: true)
        runner.expect(saves == 1 && host.displays.map(\.id) == [1, 2], "unique UUIDs still save normally")
        host.stop()
    }

    await runner.check("Configuring remote access from test mode keeps VPN pause state separate and notes retained pauses") {
        let remoteKey = PairingKey.generate()
        let gate = PreparationGate()
        defer { gate.release() }
        var savedLAN = LANHostConfiguration.disabled
        let enabling = CompanionModel(saveLANConfiguration: { savedLAN = $0 },
            localAddresses: checkLocalAddresses, loadRemoteKey: { remoteKey }, saveRemoteKey: { _ in }, deleteRemoteKey: {}, saveRemoteConfiguration: { _ in },
            contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
            inventory: { [syntheticDisplay(1)] }, liveSession: { available },
            keepAwake: KeepAwakeRecorder().hold, screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        enabling.testMode = true
        let enabledChange = enabling.configureRemoteAccess(address: "100.64.0.1", allowControl: true, keepAwake: false)
        runner.expect(enabledChange == .restarted && !enabling.testMode && !enabling.ownerPausedControl && !enabling.remoteConfiguration.ownerPaused,
                      "enabling VPN from LAN test mode does not silently pause VPN control")
        runner.expect(savedLAN.ownerPaused, "leaving diagnostics pauses only the outgoing LAN mode")
        enabling.stop()

        let editing = CompanionModel(saveLANConfiguration: { _ in },
            remoteConfiguration: RemoteHostConfiguration(enabled: true, address: "100.64.0.1:58271", allowControl: true, keepAwake: false, sharingPaused: true),
            localAddresses: checkLocalAddresses, loadRemoteKey: { remoteKey }, saveRemoteKey: { _ in }, deleteRemoteKey: {}, saveRemoteConfiguration: { _ in },
            contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
            inventory: { [syntheticDisplay(1)] }, liveSession: { available },
            keepAwake: KeepAwakeRecorder().hold, screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        editing.testMode = true
        let editChange = editing.configureRemoteAccess(address: "100.64.0.77", allowControl: true, keepAwake: false)
        runner.expect(editChange == .savedWhileStopped && editing.ownerPausedControl && editing.remoteConfiguration.ownerPaused,
                      "editing an active VPN address from test mode keeps VPN control paused")
        runner.expect(editing.remoteFeedback?.message.contains("paused") == true && editing.status == "Sharing stopped.",
                      "feedback explains the pause and preserves stopped status")
        editing.stop()
    }

    await runner.check("Terminal remote start failure preserves saved sharingPaused and stopped startTask does not retain model") {
        let suite = "VisionDesk.TerminalStop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = checkRemoteConfiguration
        config.sharingPaused = true
        config.save(to: defaults)
        let host = CompanionModel(remoteConfiguration: config, localAddresses: checkLocalAddresses,
            loadRemoteKey: { nil }, saveRemoteConfiguration: { $0.save(to: defaults) },
            contentProvider: { throw CheckError.preparationAbandoned },
            inventory: { [syntheticDisplay(1)] }, liveSession: { available })
        host.start()
        runner.expect(RemoteHostConfiguration.load(from: defaults).sharingPaused && host.manuallyStopped && !host.busy,
                      "immediate .stop preserves saved sharingPaused for relaunch")
        host.stop()

        let gate = PreparationGate()
        defer { gate.release() }
        weak var weakHost: CompanionModel?
        do {
            let transient = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANConfiguration: { _ in },
                contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                inventory: { [syntheticDisplay(1)] }, liveSession: { available })
            weakHost = transient
            transient.start()
            await drainMainActor(rounds: 2)
            transient.stop()
        }
        await drainMainActor(rounds: 2)
        runner.expect(weakHost == nil, "a blocked preparation task does not strongly retain CompanionModel after stop")
    }

    await runner.check("Target frame rate persists and live apply cleanly restarts only while actively sharing") {
        let suite = "VisionDesk.FrameRateChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        runner.expectEqual(CompanionModel.defaultTargetFrameRateKey, "VisionDesk.targetFrameRate", "preference key matches contract")
        runner.expectEqual(CompanionModel.loadTargetFrameRate(defaults: defaults), .auto, "unset preference defaults to auto")
        defaults.set(999, forKey: CompanionModel.defaultTargetFrameRateKey)
        runner.expectEqual(CompanionModel.loadTargetFrameRate(defaults: defaults), .auto, "unknown saved value falls back to auto")

        let idle = CompanionModel(saveTargetFrameRate: { CompanionModel.persistTargetFrameRate($0, defaults: defaults) },
                                  saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(1)] }, liveSession: { available })
        runner.expectEqual(idle.targetFrameRate, .auto, "model defaults to auto frame rate")
        runner.expect(idle.setTargetFrameRate(.fps90), "setTargetFrameRate succeeds while stopped")
        runner.expectEqual(idle.targetFrameRate, .fps90, "in-memory frame rate updates")
        runner.expectEqual(CompanionModel.loadTargetFrameRate(defaults: defaults), .fps90, "frame rate persists to defaults")
        runner.expectEqual(defaults.integer(forKey: "VisionDesk.targetFrameRate"), 90, "raw value stored under expected key")
        idle.manuallyStopped = true
        idle.applyTargetFrameRate(.fps60)
        runner.expect(idle.targetFrameRate == .fps60 && !idle.busy && !idle.sharing && idle.manuallyStopped,
                      "applyTargetFrameRate while stopped saves without restarting or clearing manual stop")
        idle.stop()

        let remoteGate = PreparationGate()
        defer { remoteGate.release() }
        let remoteKey = PairingKey.generate()
        let keepAwake = KeepAwakeRecorder()
        let remote = RemoteHostConfiguration(enabled: true, address: "100.64.0.1:58271", allowControl: true, keepAwake: true)
        var remoteRateSaves = 0
        let remoteHost = CompanionModel(
            saveTargetFrameRate: { _ in remoteRateSaves += 1 },
            saveLANConfiguration: { _ in },
            remoteConfiguration: remote, localAddresses: checkLocalAddresses,
            loadRemoteKey: { remoteKey }, saveRemoteConfiguration: { _ in },
            contentProvider: { await remoteGate.waitUntilReleased(); throw CheckError.preparationAbandoned },
            inventory: { [syntheticDisplay(1)] }, liveSession: { available },
            keepAwake: keepAwake.hold, screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        remoteHost.sharing = true
        remoteHost.attach(link())
        runner.expect(!remoteHost.setTargetFrameRate(.fps120) && remoteHost.targetFrameRate == .auto && remoteRateSaves == 0,
                      "setTargetFrameRate refuses edits while sharing")
        let beforeRemoteGen = remoteHost.generation
        remoteHost.applyTargetFrameRate(.auto)
        runner.expectEqual(remoteHost.generation, beforeRemoteGen, "unchanged frame rate does not restart sharing")
        remoteHost.applyTargetFrameRate(.fps120)
        runner.expectEqual(remoteHost.targetFrameRate, .fps120, "live apply updates frame rate")
        runner.expectEqual(remoteRateSaves, 1, "live apply persists frame rate once")
        runner.expect(remoteHost.busy && !remoteHost.sharing && !remoteHost.manuallyStopped && remoteHost.generation == beforeRemoteGen + 2,
                      "live apply cleanly restarts an active remote session without marking manually stopped")
        runner.expectEqual(remoteHost.lastHeadsetNotice, HeadsetNotice.restarting, "connected headset receives restarting notice")
        runner.expect(remoteHost.remoteConfiguration.enabled && remoteHost.remoteConfiguration.allowControl && keepAwake.ends == 0,
                      "remote route, standing control, and keep-awake hold stay intact across restart")
        remoteHost.attach(link())
        remoteHost.receive(DeskMessage(kind: "heartbeat"))
        runner.expect(remoteHost.controlEnabled, "standing remote control resumes after live-apply restart")
        let busyGen = remoteHost.generation
        remoteHost.applyTargetFrameRate(.fps90)
        runner.expect(remoteHost.targetFrameRate == .fps90 && remoteHost.generation == busyGen,
                      "apply while busy updates without triggering a second concurrent restart")
        remoteHost.stop()

        let lanGate = PreparationGate()
        defer { lanGate.release() }
        let lanKey = PairingKey.generate()
        var qualitySaves: [DisplayQuality] = []
        let lan = LANHostConfiguration(enabled: true, allowControl: true, ownerPaused: true)
        let lanHost = CompanionModel(
            saveDisplayQuality: { qualitySaves.append($0) },
            lanConfiguration: lan, loadLANKey: { lanKey }, saveLANConfiguration: { _ in },
            contentProvider: { await lanGate.waitUntilReleased(); throw CheckError.preparationAbandoned },
            inventory: { [syntheticDisplay(1)] }, liveSession: { available },
            screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        lanHost.sharing = true
        let beforeLanGen = lanHost.generation
        lanHost.applyDisplayQuality(.automatic)
        runner.expectEqual(lanHost.generation, beforeLanGen, "unchanged display quality does not restart sharing")
        lanHost.applyDisplayQuality(.efficient)
        runner.expectEqual(lanHost.displayQuality, .efficient, "live apply updates display quality")
        runner.expectEqual(qualitySaves, [.efficient], "live apply persists display quality")
        runner.expect(lanHost.busy && !lanHost.manuallyStopped && !lanHost.remoteConfiguration.enabled
                      && lanHost.lanConfiguration.enabled && lanHost.lanConfiguration.allowControl && lanHost.ownerPausedControl,
                      "LAN route, standing control setting, and owner pause survive live quality restart")
        lanHost.stop()
    }

    await runner.check("Clipboard sync is opt-in, persisted, gated on capability and real control, and bounded") {
        let suite = "VisionDesk.ClipboardChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        runner.expect(!CompanionModel.loadAllowClipboard(defaults: defaults), "clipboard sync defaults to off")
        CompanionModel.persistAllowClipboard(true, defaults: defaults)
        runner.expect(CompanionModel.loadAllowClipboard(defaults: defaults) && defaults.bool(forKey: "VisionDesk.allowClipboard"),
                      "clipboard preference persists under VisionDesk.allowClipboard")
        defaults.removeObject(forKey: "VisionDesk.allowClipboard")

        var clipboardValue: String? = "mac-secret"
        var reads = 0
        var written: [String] = []
        var trusted = true
        var session = available
        let host = CompanionModel(
            lanConfiguration: LANHostConfiguration(enabled: true), saveLANConfiguration: { _ in },
            inventory: { [syntheticDisplay(1)] }, liveSession: { session },
            screenCaptureAccess: { true },
            controlAccess: InputPermissionCache(isTrusted: { trusted }, canPostEvents: { true }),
            saveAllowClipboard: { CompanionModel.persistAllowClipboard($0, defaults: defaults) },
            readClipboard: { reads += 1; return clipboardValue },
            writeClipboard: { written.append($0) })
        let reqID = UUID().uuidString
        runner.expect(!host.allowClipboard, "model starts with allowClipboard disabled")

        let first = link()
        host.attach(first)
        host.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, clipboardSync: true))
        runner.expect(host.peerOfferedClipboardSync && !host.peerSupportsClipboardSync,
                      "peer offer is recorded without negotiating while allowClipboard is off")
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        host.peerSupportsClipboardSync = true
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-off", clipboardRequestID: reqID))
        runner.expect(reads == 0 && written.isEmpty, "clipboard sync is blocked when allowClipboard is off")

        host.setAllowClipboard(true)
        runner.expect(host.allowClipboard && CompanionModel.loadAllowClipboard(defaults: defaults),
                      "setAllowClipboard updates and persists opt-in")
        host.peerSupportsClipboardSync = false
        host.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, clipboardSync: true))
        runner.expect(!host.peerSupportsClipboardSync, "failed send on unstarted channel does not mark clipboardSync negotiated")
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-unnegotiated"))
        runner.expect(reads == 0 && written.isEmpty, "clipboard sync is blocked until negotiated")

        host.peerSupportsClipboardSync = true
        host.revoke()
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-no-control"))
        runner.expect(reads == 0 && written.isEmpty, "clipboard sync is blocked when control is disabled")

        host.testMode = true
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        runner.expect(host.controlEnabled && host.testMode, "test mode input enabled")
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-test-mode"))
        runner.expect(reads == 0 && written.isEmpty, "clipboard sync is blocked in testMode")

        host.testMode = false
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        runner.expectEqual(reads, 1, "authorized requestClipboard reads the injected pasteboard")
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "from-headset", clipboardRequestID: reqID))
        runner.expectEqual(written, ["from-headset"], "authorized clipboard message writes the injected pasteboard")

        clipboardValue = "SECRET-MARKER-" + String(repeating: "x", count: DeskMessage.maximumClipboardBytes)
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        runner.expectEqual(reads, 2, "oversize clipboard request inspects length")
        runner.expect(host.lastHeadsetNotice?.contains("too large") == true, "oversize clipboard emits status notice")
        runner.expect(host.lastHeadsetNotice?.contains("SECRET-MARKER") == false && !host.status.contains("SECRET-MARKER"),
                      "oversize clipboard notice never leaks content")
        clipboardValue = "small"

        host.setAllowClipboard(false)
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-after-toggle"))
        runner.expect(reads == 2 && written == ["from-headset"], "toggling allowClipboard off immediately blocks sync")

        host.setAllowClipboard(true)
        trusted = false
        host.receive(DeskMessage(kind: "heartbeat"))
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-no-ax"))
        runner.expect(written == ["from-headset"] && !host.controlEnabled, "lost Accessibility blocks clipboard and revokes control")
        trusted = true

        clipboardValue = nil
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        let noticeBeforeNil = host.lastHeadsetNotice
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        runner.expect(reads == 3 && host.lastHeadsetNotice == noticeBeforeNil,
                      "empty/nil clipboard reads cleanly without reporting an oversize error")

        let second = link()
        host.peerSupportsClipboardSync = true
        host.peerOfferedClipboardSync = true
        host.attach(second)
        runner.expect(!host.peerSupportsClipboardSync && !host.peerOfferedClipboardSync, "attach resets clipboard negotiation")
        host.peerSupportsClipboardSync = true
        host.controlEnabled = true
        host.receive(DeskMessage(kind: "requestClipboard", clipboardRequestID: reqID))
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-stale-heartbeat"))
        runner.expect(reads == 3 && written == ["from-headset"], "clipboard sync is blocked without a fresh heartbeat")
        host.peerOfferedClipboardSync = true
        second.onState?(.disconnected("Link lost"))
        runner.expect(!host.peerSupportsClipboardSync && !host.peerOfferedClipboardSync, "persistent disconnect resets clipboard negotiation")
        host.peerSupportsClipboardSync = true
        host.peerOfferedClipboardSync = true
        host.stop()
        runner.expect(!host.peerSupportsClipboardSync && !host.peerOfferedClipboardSync, "stop resets clipboard negotiation")

        host.attach(link())
        host.peerSupportsClipboardSync = true
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        session = HostSessionObservation(onConsole: true, screenLocked: true, displaysAsleep: false)
        host.receive(DeskMessage(kind: "clipboard", clipboardText: "blocked-locked"))
        runner.expect(written == ["from-headset"] && !host.connected, "locked host blocks clipboard and tears down session")
        host.stop()
    }

    await runner.check("System shortcut keys require negotiated capability and reset across connections") {
        let displayID = CGMainDisplayID()
        let host = CompanionModel(lanConfiguration: LANHostConfiguration(enabled: true),
            saveLANConfiguration: { _ in }, inventory: { [syntheticDisplay(displayID)] },
            liveSession: { available }, screenCaptureAccess: { true }, controlAccess: controlAccess(true))
        let first = link()
        host.attach(first)
        host.testMode = true
        host.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, systemShortcutKeys: true))
        runner.expect(!host.peerSupportsSystemShortcutKeys, "failed send on unstarted channel does not mark systemShortcutKeys negotiated")
        host.receive(DeskMessage(kind: "heartbeat"))
        host.enableInput()
        host.receive(DeskMessage(kind: "input", displayID: displayID, action: "key", text: "cmd+tab"))
        runner.expect(host.inputCount == 0 && host.controlEnabled, "unnegotiated system key is rejected without revoking control")
        host.receive(DeskMessage(kind: "input", displayID: displayID, action: "key", text: "cmd+c"))
        runner.expectEqual(host.inputCount, 1, "ordinary shortcut keys remain accepted without systemShortcutKeys")
        host.peerSupportsSystemShortcutKeys = true
        host.receive(DeskMessage(kind: "input", displayID: displayID, action: "key", text: "cmd+tab"))
        runner.expectEqual(host.inputCount, 2, "negotiated system key is admitted")
        first.onState?(.disconnected("Link lost"))
        runner.expect(!host.peerSupportsSystemShortcutKeys, "persistent disconnect resets systemShortcutKeys")
        host.peerSupportsSystemShortcutKeys = true
        host.attach(link())
        runner.expect(!host.peerSupportsSystemShortcutKeys, "attach resets systemShortcutKeys")
        host.peerSupportsSystemShortcutKeys = true
        host.stop()
        runner.expect(!host.peerSupportsSystemShortcutKeys, "stop resets systemShortcutKeys")
    }
}
