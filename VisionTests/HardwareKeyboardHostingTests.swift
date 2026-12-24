import DeskCore
import SwiftUI
import UIKit
import XCTest
@testable import VisionDesk

@MainActor
final class HardwareKeyboardHostingTests: XCTestCase {
    @MainActor private final class Route: ObservableObject {
        @Published var id: UInt32 = 0
        var visible = false
    }

    @MainActor private struct LateDisplay: View {
        @ObservedObject var route: Route
        let model: DeskClientModel
        var body: some View {
            DisplayWindow(model: model, displayID: route.id)
                .onAppear { route.visible = true }
        }
    }

    func testActiveWindowBindsVideoAndKeyboardWhenDisplayArrivesAfterAppearance() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        session.model.hardwareKeyboardIsConnected = { true }
        let hints = { session.mac.received.compactMap(\.fullSizeDisplayIDs) }
        XCTAssertTrue(session.mac.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                                   windowPacing: true)))
        try await Loopback.waitUntil { hints() == [[]] }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let route = Route()
        let registry = DeskWindowRegistry(activate: { _ in }, destroy: { _ in })
        let controller = UIHostingController(rootView: LateDisplay(route: route, model: session.model)
            .environmentObject(registry).environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.frame = CGRect(x: 0, y: 0, width: 900, height: 650)
        defer {
            session.model.disconnect()
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        window.makeKeyAndVisible()
        try await Loopback.waitUntil { route.visible }
        XCTAssertEqual(hints(), [[]])
        route.id = 1
        try await Loopback.waitUntil { hints().last == [1] }
        XCTAssertTrue(session.mac.sendFrame(session.frame, displayID: 1))
        try await Loopback.waitUntil { session.model.canControl(displayID: 1) }
        XCTAssertNil(session.model.keyboardPresentationTarget)
        session.model.selectHardwareKeyboard(displayID: 1)
        XCTAssertEqual(session.model.keyboardPresentationTarget?.presenter, .display(1))
        route.id = 0
        try await Loopback.waitUntil { hints().last == [] }
        XCTAssertNil(session.model.keyboardPresentationTarget)
        XCTAssertEqual(hints(), [[], [1], []])
        XCTAssertTrue(session.mac.actions.isEmpty)
    }

    func testStreamedDisplayHostsAndFocusesPhysicalReceiverWithoutASheet() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        try await session.grantControl()
        try await Loopback.waitUntil { session.model.keyboard.isSupported }
        session.model.hardwareKeyboardIsConnected = { true }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let registry = DeskWindowRegistry(activate: { _ in }, destroy: { _ in })
        let controller = UIHostingController(rootView:
            DisplayWindow(model: session.model, displayID: 1)
                .environmentObject(registry)
                .environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 900, height: 650)
        window.rootViewController = controller
        let otherWindow = UIWindow(windowScene: scene)
        otherWindow.rootViewController = UIViewController()
        // A Mac keeps sending pictures. Hardware typing ends on purpose once the last one expires,
        // which a single frame does while a slow machine renders the window.
        let freshFrames = Task { @MainActor in
            while !Task.isCancelled && session.model.isLinked {
                _ = session.mac.sendFrame(session.frame, displayID: 1)
                do { try await Task.sleep(for: .milliseconds(300)) }
                catch { return }
            }
        }
        defer {
            freshFrames.cancel()
            session.model.disconnect()
            otherWindow.isHidden = true
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        window.makeKeyAndVisible()
        for _ in 0..<12 { await Task.yield(); controller.view.layoutIfNeeded() }
        XCTAssertNil(session.model.keyboardPresentationTarget, "Rendering does not claim keyboard focus.")
        try await Loopback.waitUntil { session.model.canControl(displayID: 1) }
        session.model.selectHardwareKeyboard(displayID: 1)
        let target = try XCTUnwrap(session.model.keyboardPresentationTarget)
        XCTAssertTrue(target.usesHardwareKeyboard)
        try await Loopback.waitUntil {
            controller.view.layoutIfNeeded()
            return self.receivers(in: controller.view).first?.isFirstResponder == true
        }
        let receiver = try XCTUnwrap(receivers(in: controller.view).first)
        XCTAssertTrue(receiver.window === window, "The receiver must be in the actual key screen window, not an ornament.")
        XCTAssertNil(controller.presentedViewController, "Physical typing requires no keyboard sheet.")
        XCTAssertNotNil(receiver.inputView, "The physical receiver suppresses the software keyboard.")
        XCTAssertFalse(receiver.point(inside: .zero, with: nil),
                       "The collapsed physical receiver must not intercept screen input.")
        try await Loopback.waitUntil { receiver.isEditable && session.model.canControl(displayID: 1) }
        receiver.insertText("PHYSICAL-HOSTED-🙂")
        try await Loopback.waitUntil { session.mac.received.contains { $0.text == "PHYSICAL-HOSTED-🙂" } }
        try await Loopback.waitUntil { session.model.keyboardPendingCount == 0 }
        XCTAssertEqual(session.mac.received.filter { $0.text == "PHYSICAL-HOSTED-🙂" }.count, 1)
        XCTAssertTrue(receiver.isFirstResponder)

        session.model.selectHardwareKeyboard(displayID: 1)
        for _ in 0..<8 { await Task.yield(); controller.view.layoutIfNeeded() }
        XCTAssertEqual(session.model.keyboardPresentationTarget?.id, target.id,
                       "Repeated selection of the active display must reuse its target.")
        XCTAssertTrue(receivers(in: controller.view).first === receiver,
                      "Repeated selection must keep the live native receiver instead of recreating it.")
        XCTAssertTrue(receiver.isFirstResponder)

        otherWindow.makeKeyAndVisible()
        try await Loopback.waitUntil { session.model.keyboardPresentationTarget == nil }
        receiver.insertText("STALE-RECEIVER")
        XCTAssertFalse(session.mac.received.contains { $0.text == "STALE-RECEIVER" })
        window.makeKey()
        for _ in 0..<12 { await Task.yield(); controller.view.layoutIfNeeded() }
        XCTAssertNil(session.model.keyboardPresentationTarget, "Returning to a window cannot replay keyboard ownership.")

        // Rendering a capture blocks the main thread, so it comes after every timed check.
        let capture = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
            _ = controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: capture)
        attachment.name = "physical-keyboard-production-display"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func receivers(in view: UIView) -> [RemoteKeyboardTextView] {
        (view as? RemoteKeyboardTextView).map { [$0] } ?? view.subviews.flatMap(receivers)
    }
}
