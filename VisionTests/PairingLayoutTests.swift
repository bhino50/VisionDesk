import SwiftUI
import UIKit
import XCTest
@testable import VisionDesk

@MainActor
final class PairingLayoutTests: XCTestCase {
    /// Exercise the production window and text controls at minimum size. An outer
    /// vertical scroller would also move Connect and Cancel away with the form.
    func testPairingHasOneVerticalScrollerEvenAtLargeType() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let prior = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let model = Loopback.model()
        let registry = DeskWindowRegistry()
        defer {
            model.disconnect()
            window.isHidden = true
            prior?.makeKey()
        }

        for size in [DynamicTypeSize.large, .accessibility2] {
            let controller = UIHostingController(rootView:
                WorkspaceWindow(model: model)
                    .environmentObject(registry)
                    .dynamicTypeSize(size)
                    .frame(width: 720, height: 600)
            )
            window.rootViewController = controller
            window.makeKeyAndVisible()
            for _ in 0..<10 {
                await Task.yield()
                controller.view.layoutIfNeeded()
            }

            let scrolls = descendants(controller.view).compactMap { $0 as? UIScrollView }
                .filter { !($0 is UITextView) && $0.bounds.width > 300 && $0.bounds.height > 70 }
            XCTAssertFalse(scrolls.isEmpty, "The pairing form must have usable space for scrolling.")
            for scroll in scrolls {
                var parent = scroll.superview
                while let ancestor = parent {
                    XCTAssertFalse(scrolls.contains(where: { $0 === ancestor }),
                                   "A second scroll view hides the action row.")
                    parent = ancestor.superview
                }
            }
        }
    }

    private func descendants(_ root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap(descendants)
    }
}
