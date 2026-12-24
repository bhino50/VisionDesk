import DeskCore
import Foundation
import UIKit
import XCTest
@testable import VisionDesk

/// Real native receivers route through the production model and authenticated loopback.
/// No receiver is attached to a window, so these lifecycle tests never raise a keyboard.
@MainActor
final class KeyboardOwnershipTests: XCTestCase {
    func testReplacingSameDisplayKeyboardRejectsOldSheetInputAndCancellation() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        let first = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        let oldReceiver = makeReceiver(model: session.model, target: first)
        defer { oldReceiver.endInputSession() }
        let replacement = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        let currentReceiver = makeReceiver(model: session.model, target: replacement)
        defer { currentReceiver.endInputSession() }
        XCTAssertNotEqual(first.id, replacement.id)
        _ = try await holdTyping(currentReceiver, session: session)
        let pending = session.model.keyboardPendingCount
        XCTAssertGreaterThan(pending, 1)
        // UIKit can deliver one last event or dismantle an old receiver before SwiftUI has
        // applied the new ownership state. Its callbacks still carry the old token.
        oldReceiver.insertText("obsolete sheet")
        oldReceiver.sendRemoteKey("return")
        oldReceiver.endInputSession()
        session.model.closeKeyboard(first)
        XCTAssertFalse(session.model.sendKeyboardText("obsolete sheet", target: first))
        session.model.sendKeyboardKey("return", target: first)
        XCTAssertEqual(session.model.keyboardPresentationTarget, replacement)
        XCTAssertEqual(session.model.keyboardPendingCount, pending,
                       "An old sheet on the same screen must not cancel the replacement's queue.")
        session.model.closeKeyboard(replacement)
        XCTAssertEqual(session.model.keyboardPendingCount, 0)
        XCTAssertNil(session.model.keyboardPresentationTarget)
    }

    func testChangingKeyboardDestinationCancelsQueuedTextAndIgnoresOldReceipt() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        let first = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        session.mac.keyboardAcknowledgements = false
        XCTAssertTrue(session.model.sendKeyboardText(Self.edit, target: first))
        try await Loopback.waitUntil { session.mac.received.contains { $0.keyboardRequestID != nil } }
        let receipt = try XCTUnwrap(session.mac.received.first { $0.keyboardRequestID != nil })
        let replacement = try XCTUnwrap(session.model.openKeyboard(displayID: 2))
        XCTAssertEqual(session.model.keyboardPendingCount, 0)
        session.mac.keyboardAcknowledgements = true
        XCTAssertTrue(session.mac.send(DeskMessage(kind: "keyboardResult", keyboardRequestID: receipt.keyboardRequestID,
                                                   keyboardResult: "posted")))
        XCTAssertTrue(session.model.sendKeyboardText("current screen", target: replacement))
        try await Loopback.waitUntil { session.model.keyboardPendingCount == 0 }
        let delivered = session.mac.received.filter { $0.keyboardRequestID != nil }
        XCTAssertEqual(delivered.filter { $0.displayID == 1 }.count, 1,
                       "A late receipt cannot revive the former destination's remaining text.")
        XCTAssertEqual(delivered.filter { $0.displayID == 2 }.map(\.text), ["current screen"])
    }

    func testDisconnectAndRemovedScreenInvalidateKeyboardPresentation() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        let first = try XCTUnwrap(session.model.openKeyboard(displayID: 2))
        session.model.receive(DeskMessage(kind: "displays", displays: [DeskFixtures.display]))
        XCTAssertNil(session.model.keyboardPresentationTarget)
        XCTAssertFalse(session.model.sendKeyboardText("removed screen", target: first))
        XCTAssertNil(session.model.openKeyboard(displayID: 2))
        let remaining = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        session.model.disconnect()
        XCTAssertNil(session.model.keyboardPresentationTarget)
        XCTAssertFalse(session.model.sendKeyboardText("ended session", target: remaining))
        XCTAssertNil(session.model.openKeyboard(displayID: 1))
    }

    func testReconnectRequiresAnExplicitNewKeyboardOpening() async throws {
        let session = try await Loopback.directSession()
        defer { session.close() }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        let oldTarget = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        let oldReceiver = makeReceiver(model: session.model, target: oldTarget)
        defer { oldReceiver.endInputSession() }

        session.model.disconnect()
        try await Loopback.waitUntil { !session.mac.isConnected }
        session.model.pairingCode = session.mac.key.displayValue
        session.model.connectDirectly()
        try await Loopback.waitUntil(timeout: 15) { session.model.isLinked && session.mac.sessionCount == 2 }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }

        XCTAssertNil(session.model.keyboardPresentationTarget)
        oldReceiver.insertText("must not cross sessions")
        XCTAssertFalse(session.model.sendKeyboardText("obsolete keyboard", target: oldTarget))
        let current = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        XCTAssertNotEqual(current.id, oldTarget.id)
        XCTAssertTrue(session.model.sendKeyboardText("new session", target: current))
        try await Loopback.waitUntil { session.model.keyboardPendingCount == 0 }
        XCTAssertEqual(session.mac.received(inSession: 2).filter { $0.keyboardRequestID != nil }.map(\.text),
                       ["new session"])
    }

    func testDismissingUnrelatedPortraitKeyboardPreservesOtherScreensTyping() async throws {
        try await assertUnrelatedCancellationIsHarmless(.dismiss)
    }

    func testPausingUnrelatedPortraitKeyboardPreservesOtherScreensTyping() async throws {
        try await assertUnrelatedCancellationIsHarmless(.disable)
    }

    func testDetachingUnrelatedPortraitKeyboardPreservesOtherScreensTyping() async throws {
        try await assertUnrelatedCancellationIsHarmless(.detach)
    }

    func testRotatingUnrelatedPortraitPreservesOtherScreensTyping() async throws {
        try await assertDisplayChange(.rotate, displayID: 1, preservesTyping: true)
    }

    func testRemovingUnrelatedPortraitPreservesOtherScreensTyping() async throws {
        try await assertDisplayChange(.remove, displayID: 1, preservesTyping: true)
    }

    func testRotatingOwningPortraitCancelsItsPendingTyping() async throws {
        try await assertDisplayChange(.rotate, displayID: 2, preservesTyping: false)
    }

    func testRemovingOwningPortraitCancelsItsPendingTyping() async throws {
        try await assertDisplayChange(.remove, displayID: 2, preservesTyping: false)
    }

    func testDismissingOwningPortraitKeyboardStillCancelsItsPendingTyping() async throws {
        let session = try await preparedSession()
        let receiver = makeReceiver(model: session.model, displayID: 2)
        defer { receiver.endInputSession(); session.close() }
        let first = try await holdTyping(receiver, session: session)
        receiver.endInputSession()
        XCTAssertEqual(session.model.keyboardPendingCount, 0)
        XCTAssertNotNil(session.model.keyboardNotice)
        XCTAssertTrue(session.mac.send(DeskMessage(kind: "keyboardResult", keyboardRequestID: first.keyboardRequestID,
                                                   keyboardResult: "posted")))
        try await Loopback.pause(0.08)
        XCTAssertEqual(session.mac.received.filter { $0.keyboardRequestID != nil }.count, 1,
                       "Ending the actual destination must not send its remaining queued operations.")
    }

    private enum Cancellation { case dismiss, disable, detach }
    private enum DisplayChange { case rotate, remove }
    private static let edit = "first 👩🏽‍💻\nsecond e\u{301}\t第三"

    private func assertUnrelatedCancellationIsHarmless(_ cancellation: Cancellation) async throws {
        let session = try await preparedSession()
        let unrelated = makeReceiver(model: session.model, displayID: 1)
        let owner = makeReceiver(model: session.model, displayID: 2)
        defer { unrelated.endInputSession(); owner.endInputSession(); session.close() }
        let first = try await holdTyping(owner, session: session)
        let pending = session.model.keyboardPendingCount
        switch cancellation {
        case .dismiss:
            unrelated.endInputSession()
        case .disable:
            configure(unrelated, model: session.model, displayID: 1, enabled: false)
        case .detach:
            // The native lifecycle hook sees no window, as it does after UIKit detaches it.
            unrelated.didMoveToWindow()
        }
        XCTAssertEqual(session.model.keyboardPendingCount, pending,
                       "Only the destination that owns the admitted queue may cancel it.")
        XCTAssertNil(session.model.keyboardNotice)
        session.mac.keyboardAcknowledgements = true
        XCTAssertTrue(session.mac.send(DeskMessage(kind: "keyboardResult", keyboardRequestID: first.keyboardRequestID,
                                                   keyboardResult: "posted")))
        try await Loopback.waitUntil { session.model.keyboardPendingCount == 0 }
        let delivered = session.mac.received.filter { $0.keyboardRequestID != nil }
        XCTAssertEqual(Data(try reconstructedText(delivered).utf8), Data(Self.edit.utf8),
                       "Background receiver lifecycle events cannot discard another screen's bytes.")
        XCTAssertTrue(delivered.allSatisfy { $0.displayID == 2 })
    }

    private func assertDisplayChange(_ change: DisplayChange, displayID: UInt32,
                                     preservesTyping: Bool) async throws {
        let session = try await preparedSession()
        let owner = makeReceiver(model: session.model, displayID: 2)
        defer { owner.endInputSession(); session.close() }
        let first = try await holdTyping(owner, session: session)
        let pending = session.model.keyboardPendingCount
        var displays = session.model.displays.map(\.info)
        switch change {
        case .rotate:
            let index = try XCTUnwrap(displays.firstIndex { $0.id == displayID })
            let old = displays[index]
            displays[index] = DisplayInfo(id: old.id, name: old.name, width: old.height, height: old.width,
                                          originX: old.originX, originY: old.originY,
                                          pointWidth: old.pointHeight, pointHeight: old.pointWidth)
        case .remove:
            displays.removeAll { $0.id == displayID }
        }
        // Deliver a decoded authenticated message at the production inbound boundary.
        session.model.receive(DeskMessage(kind: "displays", displays: displays))
        if preservesTyping {
            XCTAssertEqual(session.model.keyboardPendingCount, pending,
                           "Only a change to the typing destination may cancel its admitted queue.")
            XCTAssertNil(session.model.keyboardNotice)
            XCTAssertTrue(session.model.canControl(displayID: 2))
        } else {
            XCTAssertEqual(session.model.keyboardPendingCount, 0)
            XCTAssertNotNil(session.model.keyboardNotice)
        }
        session.mac.keyboardAcknowledgements = true
        XCTAssertTrue(session.mac.send(DeskMessage(kind: "keyboardResult", keyboardRequestID: first.keyboardRequestID,
                                                   keyboardResult: "posted")))
        try await Loopback.waitUntil { session.model.keyboardPendingCount == 0 }
        if preservesTyping {
            let delivered = session.mac.received.filter { $0.keyboardRequestID != nil }
            XCTAssertEqual(Data(try reconstructedText(delivered).utf8), Data(Self.edit.utf8))
            XCTAssertTrue(delivered.allSatisfy { $0.displayID == 2 })
        } else {
            try await Loopback.pause(0.08)
            XCTAssertEqual(session.mac.received.filter { $0.keyboardRequestID != nil }.count, 1,
                           "Changing or removing the destination must not resume its cancelled queue.")
        }
    }

    func testAutomaticFocusSelectsOnePresenterAndDismissalSuppressesRepeatedFocus() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        enableAutomaticKeyboard(session)
        session.model.updateKeyboardPresenter(.display(1), isActive: true)
        let firstFocus = UUID().uuidString
        sendFocus(session, id: firstFocus)
        let first = try XCTUnwrap(session.model.keyboardPresentationTarget)
        XCTAssertEqual(first.presenter, .display(1))
        XCTAssertEqual(first.automaticFocusID, firstFocus)
        sendFocus(session, id: firstFocus)
        XCTAssertEqual(session.model.keyboardPresentationTarget, first)
        session.model.closeKeyboard(first)
        sendFocus(session, id: firstFocus)
        XCTAssertNil(session.model.keyboardPresentationTarget)

        let nextFocus = UUID().uuidString
        sendFocus(session, id: nextFocus)
        let next = try XCTUnwrap(session.model.keyboardPresentationTarget)
        XCTAssertNotEqual(first.id, next.id)
        sendFocus(session, id: firstFocus, focused: false)
        session.model.closeKeyboard(first)
        XCTAssertEqual(session.model.keyboardPresentationTarget, next)
        sendFocus(session, id: nextFocus, focused: false)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        sendFocus(session, id: nextFocus)
        XCTAssertNil(session.model.keyboardPresentationTarget, "Retired focus cannot reopen a sheet.")
    }

    func testExplicitReselectionKeepsVisibleReceiverButReopensDismissedKeyboard() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        enableAutomaticKeyboard(session)
        let initialFocus = UUID().uuidString
        sendFocus(session, id: initialFocus)
        let initial = try XCTUnwrap(session.model.keyboardPresentationTarget)
        let renewedFocus = UUID().uuidString
        sendFocus(session, id: renewedFocus)
        XCTAssertEqual(session.model.keyboardPresentationTarget, initial,
                       "Renewing focus must not tear down the active native keyboard receiver.")
        XCTAssertTrue(session.model.ownsKeyboard(initial),
                      "The existing sheet's immutable target remains authorized after focus renewal.")
        sendFocus(session, id: initialFocus, focused: false)
        XCTAssertEqual(session.model.keyboardPresentationTarget, initial)
        sendFocus(session, id: renewedFocus, focused: false)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        sendFocus(session, id: UUID().uuidString)
        let replacement = try XCTUnwrap(session.model.keyboardPresentationTarget)
        session.model.closeKeyboard(replacement)
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNotNil(session.model.keyboardPresentationTarget,
                        "A new deliberate selection after Done can reopen the same Mac field.")
        XCTAssertNotEqual(session.model.keyboardPresentationTarget?.id, replacement.id)
        let current = session.model.keyboardPresentationTarget
        session.model.closeKeyboard(replacement)
        XCTAssertEqual(session.model.keyboardPresentationTarget, current,
                       "A dismissed sheet cannot close the keyboard opened by reselection.")
    }

    func testAutomaticFocusFallsBackToActiveOverviewAndRespectsManualOwnership() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        enableAutomaticKeyboard(session)
        session.model.updateKeyboardPresenter(.display(2), isActive: true)
        sendFocus(session, id: UUID().uuidString)
        let automatic = try XCTUnwrap(session.model.keyboardPresentationTarget)
        XCTAssertEqual(automatic.presenter, .overview)
        let manual = try XCTUnwrap(session.model.openKeyboard(displayID: 2))
        XCTAssertNil(manual.automaticFocusID)
        let focus = UUID().uuidString
        sendFocus(session, id: focus)
        sendFocus(session, id: focus, focused: false)
        session.model.closeKeyboard(automatic)
        XCTAssertEqual(session.model.keyboardPresentationTarget, manual)
        XCTAssertFalse(session.model.sendKeyboardText("obsolete", target: automatic))
    }

    func testAutomaticFocusRequiresCapabilityFreshScreenAndActivePresenter() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        session.model.updateKeyboardPresenter(.overview, isActive: true)
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        enableAutomaticKeyboard(session)
        sendFocus(session, id: UUID().uuidString, displayID: 99)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        session.model.updateKeyboardPresenter(.overview, isActive: false)
        let inactiveFocus = UUID().uuidString
        sendFocus(session, id: inactiveFocus)
        session.model.updateKeyboardPresenter(.overview, isActive: true)
        sendFocus(session, id: inactiveFocus)
        XCTAssertNil(session.model.keyboardPresentationTarget, "Foregrounding must not replay inactive focus.")
        session.model.display(id: 1)?.clear()
        let staleFocus = UUID().uuidString
        sendFocus(session, id: staleFocus)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        XCTAssertTrue(session.mac.sendFrame(session.frame, displayID: 1))
        try await Loopback.waitUntil { session.model.canControl(displayID: 1) }
        sendFocus(session, id: staleFocus)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNotNil(session.model.keyboardPresentationTarget)
    }

    func testAutomaticFocusClosesWhenPresenterLeavesAndOnStopOrDisconnect() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        enableAutomaticKeyboard(session)
        let focus = UUID().uuidString
        sendFocus(session, id: focus)
        XCTAssertNotNil(session.model.keyboardPresentationTarget)
        session.model.updateKeyboardPresenter(.overview, isActive: false)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        session.model.updateKeyboardPresenter(.overview, isActive: true)
        sendFocus(session, id: focus)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNotNil(session.model.keyboardPresentationTarget)
        session.model.stopControl()
        XCTAssertNil(session.model.keyboardPresentationTarget)
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        session.model.disconnect()
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNil(session.model.keyboardPresentationTarget)
    }

    func testAutomaticFocusDoesNotReplayAcrossBackgroundOrReconnect() async throws {
        let session = try await Loopback.directSession()
        defer { session.close() }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        enableAutomaticKeyboard(session)
        let focus = UUID().uuidString
        sendFocus(session, id: focus)
        XCTAssertNotNil(session.model.keyboardPresentationTarget)
        session.model.updateScene(session.scene, phase: .inactive)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        session.model.updateScene(session.scene, phase: .active)
        sendFocus(session, id: focus)
        XCTAssertNil(session.model.keyboardPresentationTarget)

        session.model.disconnect()
        try await Loopback.waitUntil { !session.mac.isConnected }
        session.model.pairingCode = session.mac.key.displayValue
        session.model.connectDirectly()
        try await Loopback.waitUntil(timeout: 15) { session.model.isLinked && session.mac.sessionCount == 2 }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNil(session.model.keyboardPresentationTarget, "A new connection must renegotiate focus support.")
        enableAutomaticKeyboard(session)
        sendFocus(session, id: focus)
        XCTAssertNil(session.model.keyboardPresentationTarget, "A prior connection's focus cannot reopen typing.")
        sendFocus(session, id: UUID().uuidString)
        XCTAssertNotNil(session.model.keyboardPresentationTarget)
    }

    func testPhysicalKeyboardRequiresConnectedDeviceFreshScreenAndDeliberateSelection() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        session.model.hardwareKeyboardIsConnected = { false }
        session.model.updateKeyboardPresenter(.display(1), isActive: true)
        session.model.selectHardwareKeyboard(displayID: 1)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        session.model.hardwareKeyboardIsConnected = { true }
        XCTAssertNil(session.model.keyboardPresentationTarget, "Connecting a keyboard cannot claim focus.")
        session.model.selectHardwareKeyboard(displayID: 2)
        XCTAssertNil(session.model.keyboardPresentationTarget, "An inactive screen cannot own hardware typing.")
        session.model.selectHardwareKeyboard(displayID: 1)
        let target = try XCTUnwrap(session.model.keyboardPresentationTarget)
        XCTAssertTrue(target.usesHardwareKeyboard)
        XCTAssertTrue(session.model.sendKeyboardText("physical unicode 世界", target: target))
        try await Loopback.waitUntil { session.model.keyboardPendingCount == 0 }
        XCTAssertTrue(session.mac.received.contains { $0.text == "physical unicode 世界" && $0.displayID == 1 })
        session.model.closeKeyboard(target)
        session.model.display(id: 1)?.clear()
        session.model.selectHardwareKeyboard(displayID: 1)
        XCTAssertNil(session.model.keyboardPresentationTarget, "Stale pixels cannot receive hardware input.")
    }

    func testPhysicalOwnershipSuppressesAutomaticSheetAndManualKeyboardCanReplaceIt() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        session.model.hardwareKeyboardIsConnected = { true }
        session.model.updateKeyboardPresenter(.display(1), isActive: true)
        enableAutomaticKeyboard(session)
        session.model.selectHardwareKeyboard(displayID: 1)
        let hardware = try XCTUnwrap(session.model.keyboardPresentationTarget)
        let focus = UUID().uuidString
        sendFocus(session, id: focus)
        sendFocus(session, id: focus, focused: false)
        XCTAssertEqual(session.model.keyboardPresentationTarget, hardware)
        let manual = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        XCTAssertFalse(manual.usesHardwareKeyboard)
        XCTAssertFalse(session.model.sendKeyboardText("late hardware", target: hardware))
        session.model.closeKeyboard(hardware)
        XCTAssertEqual(session.model.keyboardPresentationTarget, manual)
        session.model.closeKeyboard(manual)
        sendFocus(session, id: focus)
        XCTAssertNil(session.model.keyboardPresentationTarget, "Focus consumed during physical typing cannot reopen a sheet.")
    }

    func testPhysicalKeyboardDisconnectAndSceneLossRetireOwnershipWithoutResume() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        var connected = true
        session.model.hardwareKeyboardIsConnected = { connected }
        session.model.updateKeyboardPresenter(.display(1), isActive: true)
        session.model.selectHardwareKeyboard(displayID: 1)
        let first = try XCTUnwrap(session.model.keyboardPresentationTarget)
        connected = false
        XCTAssertFalse(session.model.sendKeyboardText("after unplug", target: first), "Callback gates check device presence immediately.")
        session.model.hardwareKeyboardDidDisconnect()
        XCTAssertNil(session.model.keyboardPresentationTarget)
        connected = true
        session.model.selectHardwareKeyboard(displayID: 1)
        let second = try XCTUnwrap(session.model.keyboardPresentationTarget)
        XCTAssertNotEqual(first, second)
        session.model.updateKeyboardPresenter(.display(1), isActive: false)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        session.model.updateKeyboardPresenter(.display(1), isActive: true)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        XCTAssertFalse(session.model.sendKeyboardText("retired screen", target: second))
    }

    func testExpandedShortcutsNegotiateThroughClientAndResetOnDisconnect() async throws {
        let session = try await preparedSession()
        defer { session.close() }
        let target = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        session.model.sendKeyboardKey("cmd+x", target: target)
        XCTAssertFalse(session.model.supportsExtendedKeyboardKeys)
        XCTAssertFalse(session.mac.received.contains { $0.text == "cmd+x" })
        let response = DeskMessage.extendedKeyboardCapabilities
        XCTAssertTrue(response.isValid)
        XCTAssertTrue(session.mac.send(response))
        try await Loopback.waitUntil { session.model.supportsExtendedKeyboardKeys }
        session.model.sendKeyboardKey("cmd+x", target: target)
        try await Loopback.waitUntil { session.mac.received.contains { $0.text == "cmd+x" } }
        XCTAssertEqual(session.mac.received.filter { $0.text == "cmd+x" }.count, 1)
        session.model.disconnect()
        XCTAssertFalse(session.model.supportsExtendedKeyboardKeys)
        XCTAssertFalse(session.model.keyboard.supportsExtendedKeys)
    }

    func testEnqueueOnUnavailableDisplayDoesNotCancelOtherDisplaysQueue() {
        let delivery = KeyboardDelivery()
        delivery.enable()
        delivery.canControl = { $0 == 2 }
        delivery.send = { _ in true }
        XCTAssertTrue(delivery.enqueueText("keep\nme", displayID: 2))
        let pending = delivery.pendingCount
        XCTAssertGreaterThan(pending, 0)
        XCTAssertFalse(delivery.enqueueText("blocked", displayID: 1))
        XCTAssertEqual(delivery.pendingCount, pending)
        delivery.cancel(endSession: true)
    }

    private func enableAutomaticKeyboard(_ session: LoopbackSession) {
        let capabilities = DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                       keyboardFocus: true)
        XCTAssertTrue(capabilities.isValid, "The fixture must pass the production capability validator.")
        session.model.receive(capabilities)
        session.model.updateKeyboardPresenter(.overview, isActive: true)
    }

    private func sendFocus(_ session: LoopbackSession, id: String, displayID: UInt32 = 1,
                           focused: Bool = true) {
        let message = DeskMessage(kind: "keyboardFocus", displayID: displayID,
                                  focusID: id, textInputFocused: focused)
        XCTAssertTrue(message.isValid, "The fixture must pass the production focus-message validator.")
        session.model.receive(message)
    }

    private func preparedSession() async throws -> LoopbackSession {
        let session = try await Loopback.discoveredSession()
        do {
            let screens = (1...2).map { id in
                DisplayInfo(id: UInt32(id), name: "Portrait \(id)", width: 1080, height: 1920,
                            originX: Double(id - 1) * 1080, originY: 0, pointWidth: 1080, pointHeight: 1920)
            }
            try await session.grantControl(displays: screens)
            try await Loopback.waitUntil { session.model.keyboard.isSupported }
            return session
        } catch {
            session.close()
            throw error
        }
    }

    private func holdTyping(_ receiver: RemoteKeyboardTextView, session: LoopbackSession) async throws -> DeskMessage {
        session.mac.keyboardAcknowledgements = false
        receiver.insertText(Self.edit)
        try await Loopback.waitUntil { session.mac.received.contains { $0.keyboardRequestID != nil } }
        XCTAssertGreaterThan(session.model.keyboardPendingCount, 1)
        XCTAssertEqual(receiver.text, "", "The complete edit was admitted before cancellation.")
        return try XCTUnwrap(session.mac.received.first { $0.keyboardRequestID != nil })
    }

    private func makeReceiver(model: DeskClientModel, displayID: UInt32) -> RemoteKeyboardTextView {
        let receiver = RemoteKeyboardTextView()
        configure(receiver, model: model, displayID: displayID, enabled: true)
        return receiver
    }

    private func makeReceiver(model: DeskClientModel,
                              target: DeskClientModel.KeyboardPresentationTarget) -> RemoteKeyboardTextView {
        let receiver = RemoteKeyboardTextView()
        receiver.configure(isEnabled: true, focusRequest: UUID(),
                           onText: { model.sendKeyboardText($0, target: target) },
                           onKey: { model.sendKeyboardKey($0, target: target) },
                           onCancel: { model.cancelKeyboardInputFromView(target: target) },
                           destinationID: target.displayID)
        return receiver
    }

    private func configure(_ receiver: RemoteKeyboardTextView, model: DeskClientModel,
                           displayID: UInt32, enabled: Bool) {
        receiver.configure(isEnabled: enabled, focusRequest: UUID(),
                           onText: { model.sendText($0, displayID: displayID) },
                           onKey: { model.sendKey($0, displayID: displayID) },
                           onCancel: { model.cancelKeyboardInput(displayID: displayID) }, destinationID: displayID)
    }

    private func reconstructedText(_ messages: [DeskMessage]) throws -> String {
        try messages.map { message in
            if message.action == "text" { return try XCTUnwrap(message.text) }
            switch message.text {
            case "return": return "\n"
            case "tab": return "\t"
            default: XCTFail("Unexpected keyboard action while reconstructing the edit"); return ""
            }
        }.joined()
    }
}
