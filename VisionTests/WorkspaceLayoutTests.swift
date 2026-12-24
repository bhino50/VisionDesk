import SwiftUI
import DeskCore
import DeskTransport
import UIKit
import XCTest
@testable import VisionDesk

@MainActor
final class WorkspaceLayoutTests: XCTestCase {
    func testConnectedOverviewKeepsUsableScrollingAreaAtMinimumSize() async throws {
        try await renderConnectedOverview(textSize: .large, checksAccessibility: false)
    }

    func testConnectedOverviewKeepsUsableScrollingAreaWithLargeText() async throws {
        try await renderConnectedOverview(textSize: .accessibility2, checksAccessibility: false)
    }

    func testConnectedOverviewOptionsAreAccessibleAtMinimumWindowSize() async throws {
        try await renderConnectedOverview(textSize: .large)
    }

    func testConnectedOverviewOptionsAreAccessibleWithLargeText() async throws {
        try await renderConnectedOverview(textSize: .accessibility2)
    }

    func testKeyboardSheetReceiverIsVisibleAtMinimumSize() async throws {
        try await renderKeyboard(textSize: .large)
    }

    func testKeyboardSheetReceiverIsVisibleWithLargeText() async throws {
        try await renderKeyboard(textSize: .accessibility2)
    }

    func testDisconnectedMinimumWindowDoesNotNestScrolling() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let model = DeskClientModel(
            keys: Loopback.store(MemoryKeychain()),
            preferences: MemoryRememberedMacStore())
        let controller = UIHostingController(rootView:
            WorkspaceWindow(model: model).environmentObject(DeskWindowRegistry())
                .frame(width: 720, height: 600))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        window.rootViewController = controller
        defer {
            model.disconnect()
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        window.makeKeyAndVisible()
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        // Hosting commits after the initial SwiftUI transaction.
        for _ in 0..<10 {
            await Task.yield()
            controller.view.layoutIfNeeded()
        }
        let scrollViews = descendants(controller.view).compactMap { $0 as? UIScrollView }
        XCTAssertFalse(scrollViews.isEmpty, "The actual pairing content must render its scroll view.")
        for scroll in scrollViews {
            var ancestor = scroll.superview
            while let current = ancestor {
                XCTAssertFalse(current is UIScrollView,
                               "An outer scroll view scrolls the panel's Connect/status row away.")
                ancestor = current.superview
            }
        }
        // This verifies UIKit scroll containment, not rendered button visibility.
        // visionOS offscreen drawHierarchy captures are blank on the QA runtime.
    }

    private func descendants(_ view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func renderConnectedOverview(textSize: DynamicTypeSize, checksAccessibility: Bool = true) async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let displays = (1...4).map {
            DisplayInfo(id: UInt32($0), name: "Test display \($0)", width: 1920, height: 1080,
                        originX: Double($0 - 1) * 1920, originY: 0, pointWidth: 1920, pointHeight: 1080)
        }
        try await session.grantControl(displays: displays)
        let view = WorkspaceWindow(model: session.model)
            .environmentObject(DeskWindowRegistry())
            .environment(\.dynamicTypeSize, textSize)
            .environment(\.scenePhase, .active)
        try await render(view, size: CGSize(width: 720, height: 600),
                         name: "overview-\(textSize)", session: session) { controller, window in
            // The former fixed status/help rows left only a few dozen points for screens.
            // Measure the real native viewport, independently of SwiftUI's unavailable AX tree.
            let scroll = try XCTUnwrap(self.descendants(controller.view).compactMap { $0 as? UIScrollView }
                .max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
            XCTAssertGreaterThanOrEqual(scroll.bounds.height, 240,
                                        "At least 40% of the minimum window must remain available to browse screens.")
            XCTAssertTrue(window.bounds.insetBy(dx: -1, dy: -1).contains(scroll.convert(scroll.bounds, to: window)))
            XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height,
                                 "All four screens must remain reachable through the actual scrolling content.")
            XCTAssertNil(session.model.keyboardPresentationTarget,
                         "Opening the overview and receiving frames must not request a keyboard.")
            XCTAssertFalse(self.descendants(controller.view).contains { $0 is RemoteKeyboardTextView },
                           "The overview must not create an unsolicited keyboard receiver.")
            guard checksAccessibility else { return }
            let elements = self.accessibilityDescendants(controller.view)
            guard let button = elements.first(where: {
                self.accessibilityIdentifier($0) == "workspace-options"
            }) else {
                throw XCTSkip("This hosted visionOS runtime does not expose SwiftUI button nodes through UIAccessibilityContainer. Inspect the saved compositor capture; this is not a visibility pass.")
            }
            XCTAssertTrue(button.accessibilityTraits.contains(.button))
            XCTAssertTrue(button.accessibilityLabel?.contains("Workspace settings") == true)
            let visible = UIAccessibility.convertToScreenCoordinates(window.bounds, in: window)
            XCTAssertFalse(button.accessibilityFrame.isEmpty)
            XCTAssertTrue(visible.insetBy(dx: -1, dy: -1).contains(button.accessibilityFrame),
                          "The menu containing Type on Mac must remain visible without scrolling at the minimum overview size.")
        }
    }

    private func renderKeyboard(textSize: DynamicTypeSize) async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        try await session.grantControl()
        let target = try XCTUnwrap(session.model.openKeyboard(displayID: 1))
        let view = KeyboardSheet(model: session.model, target: target)
            .environment(\.dynamicTypeSize, textSize)
            .environment(\.scenePhase, .active)
        try await render(view, size: CGSize(width: 540, height: 480),
                         name: "keyboard-\(textSize)", session: session) { controller, window in
            let receiver = try XCTUnwrap(self.descendants(controller.view).compactMap { $0 as? RemoteKeyboardTextView }.first)
            XCTAssertEqual(receiver.accessibilityLabel, "Type directly on your Mac")
            XCTAssertEqual(receiver.accessibilityIdentifier, "remote-keyboard-input")
            XCTAssertTrue(receiver.isEditable, "The connected active sheet must accept input.")
            XCTAssertGreaterThanOrEqual(receiver.bounds.height, 120)
            let frame = receiver.convert(receiver.bounds, to: window)
            XCTAssertTrue(window.bounds.insetBy(dx: -1, dy: -1).contains(frame),
                          "The actual native input field must remain visible at the minimum sheet size.")
        }
    }

    /// These use the same hosted UIKit surface as the existing layout test, with synthetic
    /// loopback pixels only. The optional hold lets an isolated simulator capture its compositor;
    /// offscreen drawHierarchy is blank on some visionOS runtimes and is not visual proof.
    private func render<Content: View>(_ content: Content, size: CGSize, name: String,
                                      session: LoopbackSession,
                                      assertions: (UIHostingController<Content>, UIWindow) throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let previousWasHidden = previousKeyWindow?.isHidden ?? false
        let controller = UIHostingController(rootView: content)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        defer {
            window.isHidden = true
            previousKeyWindow?.isHidden = previousWasHidden
            previousKeyWindow?.makeKey()
        }
        previousKeyWindow?.isHidden = true
        window.makeKeyAndVisible()
        for _ in 0..<10 {
            await Task.yield()
            controller.view.layoutIfNeeded()
        }
        try await Loopback.pause(0.2)
        controller.view.layoutIfNeeded()
        let description = accessibilityDescendants(controller.view).map {
            "\(accessibilityIdentifier($0) ?? "") | \($0.accessibilityLabel ?? "") | \($0.accessibilityFrame)"
        }.joined(separator: "\n")
        let attachment = XCTAttachment(string: description)
        attachment.name = "\(name)-accessibility"
        attachment.lifetime = .keepAlways
        add(attachment)
        let hold = min(60, max(0, Double(ProcessInfo.processInfo.environment["VISION_DESK_LAYOUT_CAPTURE_SECONDS"] ?? "0") ?? 0))
        if hold > 0 {
            NSLog("VISION_DESK_LAYOUT_READY %@", name)
            let end = Date().addingTimeInterval(hold)
            while Date() < end {
                for display in session.model.displays {
                    XCTAssertTrue(session.mac.sendFrame(session.frame, displayID: display.id))
                }
                try await Loopback.pause(0.3)
            }
        }
        try assertions(controller, window)
    }

    private func accessibilityDescendants(_ root: NSObject) -> [NSObject] {
        var seen = Set<ObjectIdentifier>()
        var result: [NSObject] = []
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            result.append(object)
            if let view = object as? UIView { view.subviews.forEach(visit) }
            let count = object.accessibilityElementCount()
            if count > 0 && count < 1_000 {
                for index in 0..<count {
                    if let element = object.accessibilityElement(at: index) as? NSObject { visit(element) }
                }
            }
        }
        visit(root)
        return result
    }

    private func accessibilityIdentifier(_ object: NSObject) -> String? {
        if let view = object as? UIView { return view.accessibilityIdentifier }
        if let element = object as? UIAccessibilityElement { return element.accessibilityIdentifier }
        return (object as? UIAccessibilityIdentification)?.accessibilityIdentifier
    }

}
