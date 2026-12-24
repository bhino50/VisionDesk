import Combine
import DeskCore
import Foundation
import SwiftUI
import UIKit
import DeskCore
import XCTest
@testable import VisionDesk

@MainActor
final class SceneHandoffTests: XCTestCase {
    func testNativeKeyboardSheetKeepsPresentingWindowAliveThroughPresentationAndDismissal() async throws {
        let session = try await Loopback.discoveredSession()
        addTeardownBlock { @MainActor in session.model.disconnect(); session.close() }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let state = NativeKeyboardSheetState(scene: scene, model: session.model)
        let controller = UIHostingController(rootView: NativeKeyboardSheetHost(model: session.model, state: state))
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let previousWasHidden = previousWindow?.isHidden ?? false
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 720)
        window.rootViewController = controller
        let freshFrames = Task { @MainActor in
            while !Task.isCancelled && session.model.isLinked {
                _ = session.mac.sendFrame(session.frame, displayID: 1)
                do { try await Task.sleep(for: .milliseconds(300)) }
                catch { return }
            }
        }
        addTeardownBlock { @MainActor in
            freshFrames.cancel()
            state.record("fixture cleanup started")
            // visionOS owns the native presentation. Dismiss through the same SwiftUI
            // binding and let it retire before destroying the hosting controller.
            state.target = nil
            let deadline = ContinuousClock.now + .seconds(3)
            while (state.sheetIsVisible || state.sheetWindow != nil), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            state.record("fixture dismissal complete; sheetVisible=\(state.sheetIsVisible)")
            let attachment = XCTAttachment(string: state.events.joined(separator: "\n"))
            attachment.name = "native-keyboard-sheet-lifecycle"
            attachment.lifetime = .keepAlways
            self.add(attachment)
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.isHidden = previousWasHidden
            if !previousWasHidden { previousWindow?.makeKey() }
        }
        window.makeKeyAndVisible()
        previousWindow?.isHidden = true
        try await Loopback.waitUntil { state.baseAppearances > 0 }
        // The loopback helper's artificial active owner would hide the very failure under
        // investigation. From here, only the production modifier on the native host owns it.
        session.model.updateScene(session.scene, phase: nil)
        try await Loopback.pause(1.2)
        XCTAssertTrue(session.model.hasActiveWindow, "The real presenting view must own the baseline session.")
        XCTAssertTrue(session.model.isLinked, "Baseline native window ownership must work before testing a sheet.")

        let target = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        state.target = target
        state.record("sheet requested")
        try await Loopback.waitUntil {
            state.sheetIsVisible && state.sheetWindow.flatMap { self.keyboardReceiver(in: $0) } != nil
        }
        let sheetWindow = try XCTUnwrap(state.sheetWindow)
        let receiver = try XCTUnwrap(keyboardReceiver(in: sheetWindow))
        state.record("sheet appeared with attached receiver; UIKit presentedController=\(controller.presentedViewController != nil)")
        // This exceeds the production one-second background/removed-window grace period.
        try await Loopback.pause(1.2)
        NSLog("VISION_DESK_NATIVE_SHEET_READY")
        let hold = min(60, max(0, Double(ProcessInfo.processInfo.environment["VISION_DESK_SHEET_CAPTURE_SECONDS"] ?? "0") ?? 0))
        if hold > 0 { try await Loopback.pause(hold) }
        XCTAssertTrue(session.model.isLinked, "Presenting Keyboard must not take the last window out of the session.")
        XCTAssertTrue(session.model.hasActiveWindow, "The native presenter must remain active while its sheet is open.")
        XCTAssertTrue(session.model.ownsKeyboard(target))
        XCTAssertEqual(session.mac.sessionCount, 1, "A transparent reconnect must not hide a lifecycle disconnect.")
        XCTAssertNotEqual(session.model.connectionMessage, "Connect again when you are ready.")
        // Presenting a sheet can stall a slow machine past the picture's expiry. Typing must come
        // back with the next frame, and nothing can expire between this check and the insertion.
        try await Loopback.waitUntil { receiver.isEditable && session.model.canControl(displayID: 1) }
        receiver.insertText("native-sheet-receipt")
        try await Loopback.waitUntil {
            session.mac.received.contains { $0.keyboardRequestID != nil && $0.text == "native-sheet-receipt" }
                && session.model.keyboardPendingCount == 0
        }

        state.target = nil
        try await Loopback.waitUntil {
            !state.sheetIsVisible && receiver.window == nil && session.model.keyboardPresentationTarget == nil
        }
        receiver.insertText("dismissed-sheet-must-not-send")
        try await Loopback.pause(1.2)
        XCTAssertTrue(session.model.isLinked)
        XCTAssertTrue(session.model.hasActiveWindow)
        XCTAssertFalse(session.model.ownsKeyboard(target))
        XCTAssertEqual(session.mac.sessionCount, 1)
        XCTAssertEqual(session.mac.received.filter { $0.keyboardRequestID != nil }.compactMap(\.text),
                       ["native-sheet-receipt"])
    }

    private func keyboardReceiver(in window: UIWindow) -> RemoteKeyboardTextView? {
        func find(_ view: UIView) -> RemoteKeyboardTextView? {
            if let receiver = view as? RemoteKeyboardTextView { return receiver }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(window)
    }

    func testClosingBackgroundScenePreservesAnotherScenesKeyboardDelivery() async throws {
        let session = try await Loopback.discoveredSession()
        let background = UUID()
        defer {
            session.model.updateScene(background, phase: nil)
            session.close()
        }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        session.model.updateScene(background, phase: .background)
        session.mac.keyboardAcknowledgements = false
        XCTAssertTrue(session.model.sendText("first\nsecond", displayID: 1))
        try await Loopback.waitUntil { session.mac.received.contains { $0.keyboardRequestID != nil } }
        let request = try XCTUnwrap(session.mac.received.first { $0.keyboardRequestID != nil })
        XCTAssertEqual(session.model.keyboardPendingCount, 3)

        session.model.updateScene(background, phase: nil)

        XCTAssertTrue(session.model.canControl(displayID: 1))
        XCTAssertEqual(session.model.keyboardPendingCount, 3,
                       "Closing an unrelated background screen must not discard accepted text")
        session.mac.keyboardAcknowledgements = true
        XCTAssertTrue(session.mac.send(DeskMessage(kind: "keyboardResult",
                                                   keyboardRequestID: request.keyboardRequestID,
                                                   keyboardResult: "posted")))
        try await Loopback.waitUntil { session.model.keyboardPendingCount == 0 }
        let input = session.mac.received.filter { $0.keyboardRequestID != nil }
        XCTAssertEqual(input.filter { $0.action == "text" }.compactMap(\.text), ["first", "second"])
        XCTAssertEqual(input.filter { $0.action == "key" }.compactMap(\.text), ["return"])
        XCTAssertNil(session.model.keyboardNotice)
    }

    func testLosingLastActiveSceneStillCancelsKeyboardDeliveryImmediately() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        session.mac.keyboardAcknowledgements = false
        XCTAssertTrue(session.model.sendText("first\nsecond", displayID: 1))
        XCTAssertEqual(session.model.keyboardPendingCount, 3)

        session.model.updateScene(session.scene, phase: .inactive)

        XCTAssertFalse(session.model.canControl)
        XCTAssertEqual(session.model.keyboardPendingCount, 0)
        XCTAssertTrue(session.model.keyboardNotice?.contains("stopped") == true)
    }

    func testUnrelatedScenesScreensAndRetiredGesturesDontDropPendingTyping() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let model = session.model, mac = session.mac
        var other = DeskFixtures.display
        other.id = 2
        try await session.grantControl(displays: [DeskFixtures.display, other])
        try await Loopback.waitUntil { model.keyboard.isSupported }
        mac.keyboardAcknowledgements = false
        let oldGesture = UUID(), point = CGPoint(x: 0.2, y: 0.5)
        model.updateGesture(token: oldGesture, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        XCTAssertTrue(model.sendText("first\nsecond", displayID: 1))
        try await Loopback.waitUntil { mac.received.contains { $0.keyboardRequestID != nil } }
        let first = try XCTUnwrap(mac.received.first { $0.keyboardRequestID != nil })
        let otherScene = UUID()
        model.updateScene(otherScene, phase: .active)
        model.updateScene(otherScene, phase: .inactive)
        model.updateScene(otherScene, phase: nil)
        model.cancelKeyboardInputFromView(displayID: 2)
        model.receive(DeskMessage(kind: "displays", displays: [DeskFixtures.display]))
        model.finishGesture(token: oldGesture, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        model.updateGesture(token: oldGesture, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        model.directTapClick(displayID: 2, at: point)
        XCTAssertEqual(model.keyboardPendingCount, 3)
        XCTAssertNil(model.keyboardNotice)
        mac.keyboardAcknowledgements = true
        XCTAssertTrue(mac.send(DeskMessage(kind: "keyboardResult", keyboardRequestID: first.keyboardRequestID,
                                          keyboardResult: "posted")))
        try await Loopback.waitUntil { model.keyboardPendingCount == 0 }
        XCTAssertEqual(mac.received.filter { $0.keyboardRequestID != nil }.compactMap(\.text), ["first", "return", "second"])
        XCTAssertEqual(mac.actions, ["move", "leftDown", "leftUp", "text", "key", "text"])
    }

    func testCancellingOwningKeyboardDefersOnlyUIAndCannotOverwriteANewEdit() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let model = session.model
        try await session.grantControl()
        try await Loopback.waitUntil { model.keyboard.isSupported }
        session.mac.keyboardAcknowledgements = false
        XCTAssertTrue(model.sendText("first\nstop", displayID: 1))
        XCTAssertEqual(model.keyboardPendingCount, 3)
        model.cancelKeyboardInputFromView(displayID: 1)
        XCTAssertEqual(model.keyboard.pendingCount, 0, "Delivery must stop synchronously.")
        XCTAssertEqual(model.keyboardPendingCount, 3, "SwiftUI presentation must wait until after view update.")
        XCTAssertTrue(model.sendText("next", displayID: 1))
        await Task.yield()
        XCTAssertEqual(model.keyboardPendingCount, 1)
        XCTAssertNil(model.keyboardNotice)
        model.cancelKeyboardInputFromView(displayID: 1)
        try await Loopback.waitUntil { model.keyboardPendingCount == 0 && model.keyboardNotice != nil }
        XCTAssertEqual(model.keyboard.pendingCount, 0)
    }

    func testCurrentScreenResizeAndAcceptedPointerActionsStillCancelTyping() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let model = session.model
        try await session.grantControl()
        try await Loopback.waitUntil { model.keyboard.isSupported }
        session.mac.keyboardAcknowledgements = false
        XCTAssertTrue(model.sendText("first\nstop", displayID: 1))
        model.directTapClick(displayID: 1, at: CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(model.keyboardPendingCount, 0)
        XCTAssertNotNil(model.keyboardNotice)
        XCTAssertTrue(model.sendText("second\nstop", displayID: 1))
        var pixelOnly = DeskFixtures.display
        pixelOnly.width *= 2
        pixelOnly.height *= 2
        model.receive(DeskMessage(kind: "displays", displays: [pixelOnly]))
        XCTAssertEqual(model.keyboardPendingCount, 0)
        XCTAssertNotNil(model.keyboardNotice)
    }

    func testLosingVideoReferenceImmediatelyEndsInputOnAffectedDisplay() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let model = session.model, mac = session.mac
        try await session.grantControl()
        try await Loopback.waitUntil { model.keyboard.isSupported }
        let point = CGPoint(x: 0.1, y: 0.3)
        model.updateGesture(token: UUID(), displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        try await Loopback.waitUntil { mac.buttonHeld }
        let predicted = DeskMessage(kind: "video", displayID: 1, video: SyntheticUnit.undecodablePredicted(sequence: 1))
        model.receive(predicted)
        XCTAssertFalse(model.canControl(displayID: 1))
        XCTAssertNil(model.pointer.activeDisplayID)
        try await Loopback.waitUntil { !mac.buttonHeld }
        XCTAssertTrue(mac.sendFrame(session.frame))
        try await Loopback.waitUntil { model.canControl(displayID: 1) }
        mac.keyboardAcknowledgements = false
        XCTAssertTrue(model.sendText("one\ntwo", displayID: 1))
        model.receive(DeskMessage(kind: "video", displayID: 1, video: SyntheticUnit.undecodablePredicted(sequence: 2)))
        XCTAssertFalse(model.canControl(displayID: 1))
        XCTAssertEqual(model.keyboardPendingCount, 0, "Even a throttled keyframe request ends input.")
    }

    func testPixelResizeImmediatelyReleasesDragButKeepsItsPlacement() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let model = session.model, mac = session.mac
        try await session.grantControl()
        let token = UUID(), start = CGPoint(x: 0.2, y: 0.6)
        model.updateGesture(token: token, displayID: 1, mode: .direct,
                            start: start, point: start, translation: .zero)
        try await Loopback.waitUntil { mac.buttonHeld }
        var resized = DeskFixtures.display
        resized.width *= 2
        resized.height *= 2
        model.receive(DeskMessage(kind: "displays", displays: [resized]))
        XCTAssertNil(model.pointer.activeDisplayID, "A new frame can arrive before the heartbeat checks freshness.")
        XCTAssertTrue(model.hasPointerPosition(displayID: 1))
        try await Loopback.waitUntil { !mac.buttonHeld }
        XCTAssertTrue(mac.sendFrame(session.frame))
        try await Loopback.waitUntil { model.canControl(displayID: 1) }
        model.updateGesture(token: token, displayID: 1, mode: .direct,
                            start: start, point: start, translation: .zero)
        XCTAssertNil(model.pointer.activeDisplayID)
        XCTAssertEqual(mac.actions, ["move", "leftDown", "leftUp"])
    }

    func testWindowReplacementKeepsSessionButImmediatelyBlocksInputDuringGap() async throws {
        let session = try await Loopback.discoveredSession()
        let replacement = UUID()
        defer {
            session.model.updateScene(replacement, phase: nil)
            session.model.disconnect()
            session.close()
        }
        let model = session.model, mac = session.mac
        XCTAssertTrue(mac.publishStatus("Control enabled", controlEnabled: true))
        try await Loopback.waitUntil { model.canControl }
        model.updateScene(session.scene, phase: nil)
        XCTAssertTrue(model.isLinked, "Removal can be followed by replacement in another scene event.")
        XCTAssertFalse(model.canControl, "A handoff never keeps input enabled with no active window.")
        try await Loopback.pause(0.1)
        model.updateScene(replacement, phase: .active)
        try await Loopback.pause(1.1)
        XCTAssertTrue(model.isLinked)
        XCTAssertEqual(mac.sessionCount, 1)
        XCTAssertTrue(model.canControl)
    }

    func testInactiveWindowKeepsTransportWhileBlockingInput() async throws {
        let session = try await Loopback.directSession()
        defer { session.model.disconnect(); session.close() }
        try await session.grantControl()
        session.model.updateScene(session.scene, phase: .inactive)
        XCTAssertFalse(session.model.canControl)
        try await Loopback.pause(1.2)
        XCTAssertTrue(session.model.isLinked)
        XCTAssertEqual(session.mac.sessionCount, 1)
        session.model.updateScene(session.scene, phase: .active)
        XCTAssertTrue(session.model.canControl)
    }

    func testBackgroundSuspendsThenForegroundReconnectsWithoutKeyboardReplay() async throws {
        let session = try await Loopback.directSession()
        defer { session.model.disconnect(); session.close() }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        session.model.updateKeyboardPresenter(.overview, isActive: true)
        session.model.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                          keyboardFocus: true))
        let focus = DeskMessage(kind: "keyboardFocus", displayID: 1,
                                focusID: UUID().uuidString, textInputFocused: true)
        session.model.receive(focus)
        XCTAssertNotNil(session.model.keyboardPresentationTarget)
        session.model.updateScene(session.scene, phase: .background)
        XCTAssertFalse(session.model.canControl)
        XCTAssertNil(session.model.keyboardPresentationTarget)
        try await Loopback.waitUntil { !session.model.isLinked && !session.mac.isConnected }
        XCTAssertFalse(session.model.isReconnecting)
        try await Loopback.pause(1.2)
        XCTAssertEqual(session.mac.sessionCount, 1, "Backgrounding never starts a retry.")
        XCTAssertFalse(session.mac.received(inSession: 1).contains { $0.kind == "stop" },
                       "Suspending must not impersonate an explicit Stop.")
        session.model.updateScene(session.scene, phase: .active)
        try await Loopback.waitUntil(timeout: 15) { session.model.isLinked && session.mac.sessionCount == 2 }
        try await session.grantControl()
        session.model.receive(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                          keyboardFocus: true))
        session.model.receive(focus)
        XCTAssertNil(session.model.keyboardPresentationTarget, "Old focus never reopens the keyboard on return.")
    }

    func testExplicitDisconnectDuringBackgroundPreventsForegroundReconnect() async throws {
        let session = try await Loopback.directSession()
        defer { session.model.disconnect(); session.close() }
        session.model.updateScene(session.scene, phase: .background)
        try await Loopback.waitUntil { !session.model.isLinked }
        session.model.disconnect()
        session.model.updateScene(session.scene, phase: .active)
        try await Loopback.pause(1.2)
        XCTAssertFalse(session.model.isLinked)
        XCTAssertFalse(session.model.isConnecting)
        XCTAssertFalse(session.model.isReconnecting)
        XCTAssertEqual(session.mac.sessionCount, 1)
    }

    func testStopSurvivesBackgroundAndIsReplayedBeforeHeartbeatOnReturn() async throws {
        let session = try await Loopback.directSession()
        defer { session.model.disconnect(); session.close() }
        try await session.grantControl()
        session.model.stopControl()
        session.model.updateScene(session.scene, phase: .background)
        try await Loopback.waitUntil { !session.model.isLinked && !session.mac.isConnected }
        session.model.updateScene(session.scene, phase: .active)
        try await Loopback.waitUntil(timeout: 15) { session.model.isLinked && session.mac.sessionCount == 2 }
        try await Loopback.waitUntil { session.mac.received(inSession: 2).contains { $0.kind == "heartbeat" } }
        let controlMessages = session.mac.received(inSession: 2).filter { $0.kind == "stop" || $0.kind == "heartbeat" }
        XCTAssertEqual(controlMessages.first?.kind, "stop")
        XCTAssertFalse(session.model.canControl)
    }

    func testOneTimeNearbyBackgroundStillDisconnectsWithoutAutoReopening() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        session.model.updateScene(session.scene, phase: .background)
        XCTAssertTrue(session.model.isLinked)
        XCTAssertFalse(session.model.canControl)
        try await Loopback.waitUntil { !session.model.isLinked }
        XCTAssertFalse(session.model.isReconnecting)
        XCTAssertTrue(session.model.displays.isEmpty)
        session.model.updateScene(session.scene, phase: .active)
        try await Loopback.pause(1.2)
        XCTAssertFalse(session.model.isLinked)
        XCTAssertFalse(session.model.isReconnecting)
        XCTAssertEqual(session.mac.sessionCount, 1)
    }
}

/// A manually hosted window has no SwiftUI App scene environment. Follow the real UIKit
/// scene's notifications rather than pinning it to active and masking a background transition.
@MainActor
private final class NativeKeyboardSheetState: ObservableObject {
    @Published var phase: ScenePhase
    @Published var target: DeskClientModel.KeyboardPresentationTarget?
    var baseAppearances = 0
    var sheetIsVisible = false
    weak var sheetWindow: UIWindow?
    var events: [String] = []
    private var observations = Set<AnyCancellable>()

    init(scene: UIWindowScene, model: DeskClientModel) {
        switch scene.activationState {
        case .foregroundActive: phase = .active
        case .foregroundInactive: phase = .inactive
        default: phase = .background
        }
        record("initial native scene \(phase)")
        let transitions: [(Notification.Name, ScenePhase)] = [
            (UIScene.didActivateNotification, .active),
            (UIScene.willDeactivateNotification, .inactive),
            (UIScene.willEnterForegroundNotification, .inactive),
            (UIScene.didEnterBackgroundNotification, .background),
            (UIScene.didDisconnectNotification, .background)
        ]
        for (name, nextPhase) in transitions {
            NotificationCenter.default.publisher(for: name, object: scene)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.record("native scene \(nextPhase)")
                    self.phase = nextPhase
                }.store(in: &observations)
        }
        model.$hasActiveWindow.sink { [weak self] in self?.record("hasActiveWindow \($0)") }
            .store(in: &observations)
        model.$isLinked.sink { [weak self] in self?.record("isLinked \($0)") }
            .store(in: &observations)
        model.$connectionMessage.sink { [weak self] in self?.record("connectionMessage \($0 ?? "none")") }
            .store(in: &observations)
        model.$keyboardPresentationTarget.sink { [weak self] in self?.record("keyboard owner \($0 == nil ? "none" : "present")") }
            .store(in: &observations)
    }

    func record(_ event: String) {
        events.append("\(ProcessInfo.processInfo.systemUptime): \(event)")
    }
}

/// Match the production order: the presenting content owns DeskWindowLifecycle, and the
/// actual native SwiftUI sheet presents production KeyboardSheet without an artificial owner.
@MainActor
private struct NativeKeyboardSheetHost: View {
    @ObservedObject var model: DeskClientModel
    @ObservedObject var state: NativeKeyboardSheetState

    var body: some View {
        VStack(spacing: 18) {
            Text("Native keyboard lifecycle test").font(.title)
            Text("Synthetic authenticated Mac session")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassBackgroundEffect()
        .onAppear { state.baseAppearances += 1; state.record("presenter appeared") }
        .onDisappear { state.record("presenter disappeared") }
        .modifier(DeskWindowLifecycle(model: model))
        .sheet(item: $state.target) { target in
            KeyboardSheet(model: model, target: target)
                .background(NativeKeyboardSheetWindowProbe { window in
                    state.sheetWindow = window
                    state.record("sheet native window \(window == nil ? "detached" : "attached")")
                })
                .onAppear { state.sheetIsVisible = true; state.record("sheet appeared") }
                .onDisappear { state.sheetIsVisible = false; state.record("sheet disappeared") }
        }
        .environment(\.scenePhase, state.phase)
    }
}

/// Native visionOS sheets can be hosted outside the presenting UIWindowScene. Observe the
/// sheet's own window rather than discovering a receiver in an unrelated presenter window.
@MainActor
private struct NativeKeyboardSheetWindowProbe: UIViewRepresentable {
    let onWindowChange: (UIWindow?) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onWindowChange = onWindowChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onWindowChange = onWindowChange
    }

    final class ProbeView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }
}
