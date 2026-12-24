import AppKit
import DeskCore
import DeskTransport
import Foundation
import ScreenCaptureKit

/// Unattended recovery of the production `CompanionModel`. Every remote model here injects its
/// pairing-key loader, live-session observation and keep-awake hold, so no check reads the real
/// Keychain, creates a power assertion, or posts a notification outside this process.
@MainActor
func runHostRecoveryChecks(_ runner: CheckRunner) async {
    let key = PairingKey.generate()
    let available = HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false)

    await runner.check("ScreenCaptureKit stops are classified by whether retrying can help") {
        runner.expectEqual(CaptureFailure(SCStreamError(.userStopped)).disposition, .stoppedByOwner, "the macOS screen-sharing controls")
        runner.expectEqual(CaptureFailure(SCStreamError(.userDeclined)).disposition, .notPermitted, "a refused recording permission")
        runner.expectEqual(CaptureFailure(SCStreamError(.missingEntitlements)).disposition, .notPermitted, "a missing entitlement")
        // systemStoppedStream (-3821), noCaptureSource, a dropped capture-service connection, internal.
        for code in [-3821, -3815, -3805, -3811] {
            let failure = CaptureFailure(NSError(domain: SCStreamErrorDomain, code: code))
            runner.expectEqual(failure.disposition, .retry, "ScreenCaptureKit code \(code) is worth retrying")
        }
        let otherDomain = NSError(domain: NSOSStatusErrorDomain, code: SCStreamError.Code.userStopped.rawValue)
        runner.expectEqual(CaptureFailure(otherDomain).disposition, .retry, "the code only counts in its own domain")
        runner.expectEqual(CaptureFailure(CheckError.preparationAbandoned).disposition, .retry, "unrelated errors keep retrying")
        runner.expectEqual(CaptureFailure(retryable: "encoder").disposition, .retry, "an encoder failure retries")
        let tooMany = CaptureFailure(DisplayLimitExceeded(count: 5))
        runner.expectEqual(tooMany.disposition, .unsupportedArrangement, "more displays than a session carries is not retried")
        runner.expect(tooMany.reason.contains("up to four displays"), "and keeps its explanation, got: \(tooMany.reason)")
        runner.expectEqual(CaptureFailure(NSError(domain: "VisionDesk", code: 2)).disposition, .retry, "other companion errors keep retrying")
    }

    await runner.check("A stop from the macOS screen-sharing controls is final, even for an unattended host") {
        var loads = 0
        let recorder = KeepAwakeRecorder()
        let gate = PreparationGate()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { loads += 1; return key },
                                   contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                   liveSession: { available }, keepAwake: recorder.hold)
        model.start()
        recorder.hold.hold()
        model.captureEnded(CaptureFailure(SCStreamError(.userStopped)))
        gate.release()
        await drainMainActor()
        runner.expect(!model.busy && !model.sharing && !model.restartPending, "sharing ends with nothing scheduled")
        runner.expect(model.status.contains("macOS screen-sharing controls"), "the status names the owner's stop, got: \(model.status)")
        runner.expect(!recorder.hold.isHeld, "the Mac is allowed to sleep again")
        try? await Task.sleep(nanoseconds: 2_300_000_000)
        model.selfHealRemoteHosting(now: ProcessInfo.processInfo.systemUptime + 100)
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        runner.expectEqual(loads, 1, "neither the retry path nor the self-heal backstop restarts it")
        model.stop()
    }

    await runner.check("A refused recording permission stops retrying and says what to allow") {
        var loads = 0
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { loads += 1; return key },
                                   contentProvider: { throw SCStreamError(.userDeclined) }, liveSession: { available },
                                   keepAwake: KeepAwakeRecorder().hold)
        model.screenPermission = true
        model.start()
        await drainMainActor()
        runner.expect(!model.busy && !model.sharing && !model.restartPending, "the host stops instead of scheduling a retry")
        runner.expect(!model.screenPermission, "the setup panel asks for the permission again")
        runner.expect(model.status.contains("Screen & System Audio Recording"), "the status says where to allow it, got: \(model.status)")
        try? await Task.sleep(nanoseconds: 2_400_000_000)
        runner.expectEqual(loads, 1, "no retry loop re-reads the key")
        model.stop()
    }

    await runner.check("Switching a display between 1x and Retina at the same size rebuilds capture") {
        var backing = 1920
        let model = CompanionModel(loadLANKey: { key }, saveLANKey: { _ in }, saveLANConfiguration: { _ in },
                                   contentProvider: { throw CheckError.preparationAbandoned },
                                   inventory: { [syntheticDisplay(1)] }, backingPixelWidth: { _ in backing },
                                   liveSession: { available })
        model.refreshInventory()
        model.sharing = true
        model.sessionInventory = model.displays
        model.displayConfigurationChanged()
        runner.expect(model.sharing, "an unrelated display notification changes nothing")
        backing = 3840
        model.displayConfigurationChanged()
        runner.expect(!model.sharing, "the old low-resolution capture does not continue")
        model.stop()
    }

    await runner.check("A screen shape that cannot be captured waits for the owner instead of retrying") {
        var preparations = 0
        let geometryFailure = DisplayCaptureSize.Failure.unrepresentableAspectRatio
        let recorder = KeepAwakeRecorder()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { key },
                                   contentProvider: { preparations += 1; throw geometryFailure },
                                   inventory: { [syntheticDisplay(1)] }, liveSession: { available },
                                   keepAwake: recorder.hold, screenCaptureAccess: { true })
        recorder.hold.hold()
        model.start()
        await drainMainActor()
        runner.expectEqual(CaptureFailure(geometryFailure).disposition, .invalidGeometry, "an impossible aspect ratio is terminal")
        runner.expectEqual(CaptureFailure(DisplayCaptureSize.Failure.invalidSourceGeometry).disposition, .retry, "a display still settling is retried")
        runner.expect(!model.busy && !model.sharing && !model.restartPending, "impossible geometry cannot loop through automatic restarts")
        runner.expect(model.screenPermission, "a geometry rejection must not look like a refused permission")
        runner.expect(!recorder.hold.isHeld, "a rejected capture cannot keep the Mac awake")
        runner.expect(model.status.contains("Change the display resolution or arrangement"), "the status says what to change, got: \(model.status)")
        model.selfHealRemoteHosting(now: ProcessInfo.processInfo.systemUptime + 100)
        await drainMainActor()
        runner.expectEqual(preparations, 1, "the self-heal backstop leaves it stopped")
        model.stop()
    }

    await runner.check("An interrupted capture retries on its own and keeps the unattended Mac awake meanwhile") {
        var loads = 0
        let recorder = KeepAwakeRecorder()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { loads += 1; return key },
                                   contentProvider: { throw CheckError.preparationAbandoned }, liveSession: { available },
                                   keepAwake: recorder.hold)
        recorder.hold.hold()
        model.sharing = true
        model.captureEnded(CaptureFailure(NSError(domain: SCStreamErrorDomain, code: -3821)))
        runner.expect(recorder.hold.isHeld, "tearing capture down to rebuild it keeps the hold")
        runner.expect(model.restartPending, "a restart is scheduled")
        runner.expect(model.status.hasSuffix("Retrying in 2 s."), "the status says when, got: \(model.status)")
        await waitUntil(seconds: 4) { loads >= 1 }
        runner.expect(loads >= 1, "the host tried again without anyone at the Mac")
        runner.expect(recorder.hold.isHeld && recorder.ends == 0, "never released while recovering")
        model.stop()
        runner.expect(!recorder.hold.isHeld && recorder.ends == 1, "a manual stop releases it exactly once")
        runner.expect(!model.restartPending, "and cancels the pending restart")
    }

    await runner.check("Lock, sleep and session changes still release the keep-awake hold") {
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            let recorder = KeepAwakeRecorder()
            let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { key },
                                       contentProvider: { throw CheckError.preparationAbandoned }, liveSession: { available },
                                       keepAwake: recorder.hold)
            recorder.hold.hold()
            model.sharing = true
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil)
            await drainMainActor(rounds: 2)
            runner.expect(!recorder.hold.isHeld, "\(name.rawValue) gives the hold up")
            runner.expect(!model.restartPending, "\(name.rawValue) schedules nothing while suspended")
            model.stop()
        }
    }

    await runner.check("A display notification that leaves the inventory unchanged keeps the session") {
        var inventory = [syntheticDisplay(1), syntheticDisplay(2)]
        let gate = PreparationGate()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                   inventory: { inventory })
        model.start()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await drainMainActor(rounds: 2)
        runner.expect(model.busy, "an unchanged inventory leaves the session running")
        // Preparation that was left alone reaches its own outcome; an abandoned one stays quiet.
        gate.release()
        await drainMainActor()
        runner.expect(model.status.hasPrefix("Could not start sharing"), "the original session continued, got: \(model.status)")

        let second = PreparationGate()
        let restarted = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, contentProvider: { await second.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                       inventory: { inventory })
        restarted.start()
        inventory[1] = syntheticDisplay(2, pointWidth: 1_280)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await drainMainActor(rounds: 2)
        runner.expect(!restarted.busy && !restarted.sharing, "a real geometry change still stops the session")
        runner.expectEqual(restarted.status, "Selected displays changed. Restarting sharing.", "local wording")
        second.release()
        await drainMainActor()
        runner.expectEqual(restarted.status, "Selected displays changed. Restarting sharing.", "abandoned quietly")
        model.stop(); restarted.stop()
    }

    await runner.check("A real display change restarts an unattended host without letting it sleep") {
        var inventory = [syntheticDisplay(1)]
        var loads = 0
        let recorder = KeepAwakeRecorder()
        let gate = PreparationGate()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { loads += 1; return key },
                                   contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                   inventory: { inventory }, liveSession: { available }, keepAwake: recorder.hold)
        model.start()
        recorder.hold.hold()
        inventory.append(syntheticDisplay(2))
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await drainMainActor(rounds: 2)
        runner.expect(!model.busy, "the old session is torn down")
        runner.expect(recorder.hold.isHeld, "the hold survives the rebuild")
        runner.expectEqual(model.status, "Selected displays changed. Restarting sharing.", "remote wording")
        gate.release()
        await waitUntil(seconds: 3) { loads >= 2 }
        runner.expect(loads >= 2, "sharing restarts by itself")
        model.stop()
        runner.expect(!recorder.hold.isHeld, "the owner's stop releases the hold")
    }

    await runner.check("A missed resume notification cannot reopen an unattended host") {
        var observed = available
        var loads = 0
        let gate = PreparationGate()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { loads += 1; return key },
                                   contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                   liveSession: { observed }, keepAwake: KeepAwakeRecorder().hold)
        model.start()
        observed.screenLocked = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        await drainMainActor(rounds: 2)
        gate.release()
        // Neither affirmative resume notification has arrived.
        try? await Task.sleep(nanoseconds: 1_400_000_000)
        runner.expectEqual(loads, 1, "while macOS reports the Mac locked, the backstop resumes nothing")
        observed.screenLocked = false
        model.selfHealRemoteHosting(now: ProcessInfo.processInfo.systemUptime + 100)
        runner.expectEqual(loads, 1, "a live unlocked reading cannot clear latched lock and session pauses")
        runner.expect(!model.restartPending, "missing affirmative notifications keep the host paused")
        model.receiveSessionNotice(.unlocked)
        model.receiveSessionNotice(.sessionActivated)
        await waitUntil(seconds: 3) { loads >= 2 }
        runner.expect(loads >= 2, "matching resume notifications restore ordinary unattended hosting")
        model.stop()
        model.selfHealRemoteHosting(now: ProcessInfo.processInfo.systemUptime + 200)
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        runner.expect(!model.busy && !model.restartPending, "a manual stop is never overridden")
    }

    await runner.check("An unanswered sleep notice remains fail closed") {
        var loads = 0
        let gate = PreparationGate()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { loads += 1; return key },
                                   contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                   liveSession: { available }, keepAwake: KeepAwakeRecorder().hold)
        model.start()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        let notice = ProcessInfo.processInfo.systemUptime
        await drainMainActor(rounds: 2)
        gate.release()
        try? await Task.sleep(nanoseconds: 1_400_000_000)
        runner.expectEqual(loads, 1, "a recent sleep notice still pauses sharing")
        model.selfHealRemoteHosting(now: notice + CompanionModel.selfHealInterval + 20)
        runner.expectEqual(loads, 1, "elapsed awake time cannot reinterpret sleep as wake")
        runner.expect(!model.restartPending, "an unanswered sleep notice keeps the host paused")
        model.receiveSessionNotice(.didWake)
        await waitUntil(seconds: 3) { loads >= 2 }
        runner.expect(loads >= 2, "an affirmative wake restores ordinary unattended hosting")
        model.stop()
    }

    await runner.check("Session flags latch unknown, lock, console and display unavailability") {
        let unknown = HostSessionObservation(onConsole: true, screenLocked: nil, displaysAsleep: false)
        runner.expect(!unknown.isAvailable && unknown.screenLocked, "a missing lock value is unavailable rather than unlocked")
        var flags = HostSessionFlags()
        flags.apply(unknown)
        runner.expect(flags.locked && flags.blocksResume, "an unknown lock observation latches the pause")
        flags.apply(HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false))
        runner.expect(flags.locked, "a later unlocked reading cannot silently clear the latch")
        flags.apply(.unlocked, at: 100)
        runner.expect(!flags.blocksResume, "an affirmative unlock clears the lock latch")
        flags.apply(HostSessionObservation(onConsole: false, screenLocked: true, displaysAsleep: true))
        runner.expect(flags.locked && flags.sessionInactive && flags.screensAsleep, "every unavailable live signal blocks")
    }

    await runner.check("An unlock notice can precede the affirmative live reading") {
        var flags = HostSessionFlags()
        flags.apply(.locked, at: 1)
        flags.apply(.unlocked, at: 2)
        flags.apply(HostSessionObservation(onConsole: true, screenLocked: true, displaysAsleep: false))
        runner.expect(flags.blocksResume, "access stays paused while the lock is still reported")
        flags.apply(HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false))
        runner.expect(!flags.blocksResume, "the matching live confirmation permits recovery")
        flags.apply(.locked, at: 3)
        flags.apply(HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false))
        runner.expect(flags.blocksResume, "a later lock requires its own unlock notice")
    }

    await runner.check("Pause notices require their affirmative counterpart") {
        let awake = HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false)
        let pairs: [(HostSessionNotice, HostSessionNotice)] = [(.locked, .unlocked), (.willSleep, .didWake),
                                                               (.screensSlept, .screensWoke), (.sessionResigned, .sessionActivated)]
        for (notice, answer) in pairs {
            var flags = HostSessionFlags()
            flags.apply(notice, at: 100)
            runner.expect(flags.blocksResume, "\(notice) pauses sharing")
            flags.apply(awake)
            runner.expect(flags.blocksResume, "an available reading cannot expire \(notice)")
            flags.apply(answer, at: 101)
            runner.expect(!flags.blocksResume, "\(answer) affirmatively answers \(notice)")
        }
        var paused = HostSessionFlags()
        paused.apply(.screensSlept, at: 100)
        paused.apply(HostSessionObservation(onConsole: true, screenLocked: true, displaysAsleep: false))
        runner.expect(paused.locked, "a live lock is honored alongside another pause")
    }

    await runner.check("A lock notice outranks a live session that has not reported the lock yet") {
        let clock = ManualClock()
        var observed = available  // macOS has not set CGSSessionScreenIsLocked yet
        var liveReads = 0
        var loads = 0
        let gate = PreparationGate()
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses, loadRemoteKey: { loads += 1; return key },
                                   contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                   inventory: { [syntheticDisplay(1)] }, liveSession: { liveReads += 1; return observed },
                                   keepAwake: KeepAwakeRecorder().hold, uptime: { clock.now })
        model.start()
        model.receiveSessionNotice(.locked)
        gate.release()
        await drainMainActor()
        let readsAtLock = liveReads
        clock.advance(by: 0.25)
        model.selfHealRemoteHosting()
        runner.expectEqual(liveReads, readsAtLock, "the backstop does not look on the next watchdog tick after a pause")
        clock.advance(by: CompanionModel.selfHealInterval)
        model.selfHealRemoteHosting()
        runner.expect(liveReads > readsAtLock, "it looks once a full interval has passed")
        runner.expect(!model.restartPending, "the notice outranks a live session still reporting unlocked")
        // A restart scheduled by mistake would fire within a second; nothing may reach start().
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        runner.expectEqual(loads, 1, "nothing starts on the locked Mac")
        observed.screenLocked = true
        clock.advance(by: CompanionModel.selfHealInterval + 1)
        model.selfHealRemoteHosting()
        runner.expect(!model.restartPending, "once macOS reports the lock the host stays paused")
        // The unlock notice is lost; macOS now reports the Mac unlocked.
        observed.screenLocked = false
        clock.advance(by: CompanionModel.selfHealInterval + 1)
        model.selfHealRemoteHosting()
        runner.expect(!model.restartPending, "a live false value cannot expire the affirmative lock notice")
        model.receiveSessionNotice(.unlocked)
        runner.expect(model.restartPending, "an affirmative unlock resumes the authorized host")
        await waitUntil(seconds: 3) { loads >= 2 }
        runner.expect(loads >= 2, "ordinary hosting starts again after the unlock")
        model.stop()
    }

    await runner.check("Active sharing reconciles a missed unavailable-session notice") {
        let clock = ManualClock()
        var observed = available
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in },
                                   remoteConfiguration: checkRemoteConfiguration, saveRemoteConfiguration: { _ in },
                                   inventory: { [syntheticDisplay(1)] }, liveSession: { observed },
                                   keepAwake: KeepAwakeRecorder().hold, uptime: { clock.now })
        model.remoteHostingRequested = true
        model.sharing = true
        model.testMode = true
        model.attach(DeskConnection(endpoint: .hostPort(host: "127.0.0.1", port: 1), key: key))
        model.receive(DeskMessage(kind: "heartbeat"))
        model.enableInput()
        runner.expect(model.connected && model.controlEnabled, "the available session keeps normal authenticated control")
        observed = HostSessionObservation(onConsole: true, screenLocked: nil, displaysAsleep: false)
        clock.advance(by: CompanionModel.selfHealInterval)
        model.selfHealRemoteHosting()
        runner.expect(!model.sharing && !model.connected && !model.controlEnabled,
                      "the active-session backstop tears down capture, channel and input on unknown lock state")
        runner.expect(model.hostSession.locked && !model.restartPending, "unknown state remains latched instead of restarting")
    }

    await runner.check("Recovery backoff doubles to its ceiling and only a stable session starts it over") {
        var backoff = RemoteRecoveryBackoff()
        runner.expectEqual(backoff.delaySeconds, 1, "a resume with no failure behind it is prompt")
        var delays: [Int] = []
        for _ in 0..<7 { backoff.recordFailure(at: 0); delays.append(backoff.delaySeconds) }
        runner.expectEqual(delays, [2, 4, 8, 16, 30, 30, 30], "the existing schedule is unchanged")
        runner.expect(!RemoteRecoveryBackoff.isStable(sharingFor: 5), "a session that fails within seconds is flapping")
        runner.expect(RemoteRecoveryBackoff.isStable(sharingFor: RemoteRecoveryBackoff.stableSessionSeconds), "a minute of sharing has recovered")
        backoff.reset()
        runner.expectEqual(backoff.delaySeconds, 1, "reset makes the next resume prompt")
        runner.expectEqual(RemoteRecoveryBackoff.status("Capture stopped: gone.", retryingIn: 4), "Capture stopped: gone. Retrying in 4 s.", "keeps punctuation")
        runner.expectEqual(RemoteRecoveryBackoff.status("Capture stopped: gone", retryingIn: 2), "Capture stopped: gone. Retrying in 2 s.", "adds a full stop")
        runner.expectEqual(RemoteRecoveryBackoff.status(" ", retryingIn: 8), "Retrying in 8 s.", "an empty reason")
    }

    await runner.check("A stall past the heartbeat window does not latch granted control off") {
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in }, contentProvider: { throw CheckError.preparationAbandoned })
        model.testMode = true
        model.connected = true
        model.receive(DeskMessage(kind: "heartbeat"))
        model.enableInput()
        runner.expect(model.controlEnabled, "the owner granted control")
        // The main thread stalls past the window, then a queued burst is processed in wire order
        // with an input ahead of the next heartbeat, before the watchdog can tick. A deliberate
        // synchronous block is the point: it is exactly what lets the input arrive first.
        usleep(1_600_000)
        model.receive(DeskMessage(kind: "input", displayID: CGMainDisplayID(), x: 0.5, y: 0.5, action: "move"))
        runner.expect(!model.controlEnabled, "a stale input is still refused and input released")
        runner.expectEqual(model.inputCount, 0, "the stale input is not applied")
        model.receive(DeskMessage(kind: "heartbeat"))
        runner.expect(model.controlEnabled, "the next heartbeat restores the grant, as the watchdog path always did")
        model.revoke()
        model.receive(DeskMessage(kind: "heartbeat"))
        runner.expect(!model.controlEnabled, "an owner Stop still holds")
        model.stop()
    }

    await runner.check("Manual Start Sharing clears a stale session latch only when live OS state is available") {
        var observed = available
        let gate = PreparationGate()
        defer { gate.release() }
        let model = CompanionModel(remoteConfiguration: checkRemoteConfiguration, localAddresses: checkLocalAddresses,
                                   loadRemoteKey: { key }, saveRemoteConfiguration: { _ in },
                                   contentProvider: { await gate.waitUntilReleased(); throw CheckError.preparationAbandoned },
                                   inventory: { [syntheticDisplay(1)] }, liveSession: { observed },
                                   keepAwake: KeepAwakeRecorder().hold)
        model.receiveSessionNotice(.locked)
        model.receiveSessionNotice(.willSleep)
        model.startSavedHosting()
        runner.expect(!model.busy && model.hostSession.blocksResume, "automatic startup remains blocked by a stale latch")
        model.start()
        runner.expect(model.busy && !model.hostSession.blocksResume, "explicit Start Sharing clears a stale latch when live state is available")
        model.stop()
        observed.screenLocked = true
        model.start()
        runner.expect(!model.busy && model.hostSession.locked, "explicit Start Sharing still refuses while actually locked")
        model.stop()
    }

    await runner.check("HostSessionFlags confirmation tokens expire after confirmationWindowSeconds") {
        let locked = HostSessionObservation(onConsole: true, screenLocked: true, displaysAsleep: false)
        var expired = HostSessionFlags()
        expired.apply(.locked, at: 100)
        expired.apply(.unlocked, at: 101)
        expired.apply(locked, at: 101)
        expired.apply(available, at: 101 + HostSessionFlags.confirmationWindowSeconds)
        runner.expect(expired.blocksResume, "expired unlock confirmation cannot clear a latch")

        var timely = HostSessionFlags()
        timely.apply(.locked, at: 100)
        timely.apply(.unlocked, at: 101)
        timely.apply(locked, at: 101)
        timely.apply(available, at: 101 + HostSessionFlags.confirmationWindowSeconds - 1)
        runner.expect(!timely.blocksResume, "timely unlock confirmation clears the latch")
    }

    await runner.check("Missed lock detected during restartPending cancels the retry and releases keepAwake") {
        let clock = ManualClock()
        var observed = available
        let recorder = KeepAwakeRecorder()
        let model = CompanionModel(remoteConfiguration: checkRemoteConfiguration, localAddresses: { ["127.0.0.1"] },
                                   loadRemoteKey: { key }, saveRemoteConfiguration: { _ in },
                                   contentProvider: { throw CheckError.preparationAbandoned },
                                   inventory: { [syntheticDisplay(1)] }, liveSession: { observed },
                                   keepAwake: recorder.hold, uptime: { clock.now })
        recorder.hold.hold()
        model.start()
        runner.expect(model.restartPending && recorder.hold.isHeld, "retry is scheduled with keepAwake held")
        observed.screenLocked = true
        clock.advance(by: CompanionModel.selfHealInterval)
        model.selfHealRemoteHosting()
        runner.expect(!model.restartPending && !recorder.hold.isHeld && model.status == CompanionModel.pausedStatus,
                      "self-heal cancels pending retry and releases keepAwake on missed lock")
        model.stop()
    }
}
