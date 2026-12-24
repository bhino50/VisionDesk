import CoreGraphics
import DeskCore
import UIKit
import XCTest
@testable import VisionDesk

@MainActor
final class HardwarePointerInputTests: XCTestCase {
    private func harness() -> (PointerInput, HardwarePointerSession, () -> [DeskMessage]) {
        let pointer = PointerInput()
        var messages: [DeskMessage] = []
        pointer.canControl = { _ in true }
        pointer.isLinked = { true }
        pointer.send = { messages.append($0); return true }
        return (pointer, HardwarePointerSession(pointer: pointer, displayID: 1), { messages })
    }

    func testPrimaryMouseDownDragsImmediatelyAndFlushesFinalPositionBeforeUp() {
        let (pointer, session, messages) = harness()
        var selected = 0
        session.onSelectScreen = { selected += 1 }
        session.begin(.primary, at: CGPoint(x: 0.2, y: 0.3))
        XCTAssertEqual(messages().map(\.action), ["move", "leftDown"])
        session.move(to: CGPoint(x: 0.4, y: 0.5))
        session.end(at: CGPoint(x: 0.8, y: 0.9))
        XCTAssertEqual(messages().filter { $0.action == "leftDown" }.count, 1)
        XCTAssertEqual(messages().filter { $0.action == "leftUp" }.count, 1)
        XCTAssertEqual(messages().suffix(2).map(\.action), ["move", "leftUp"])
        XCTAssertEqual(messages().last?.x, 0.8)
        XCTAssertEqual(messages().last?.y, 0.9)
        XCTAssertFalse(messages().contains { $0.action == "scroll" })
        XCTAssertNil(pointer.activeDisplayID)
        XCTAssertEqual(selected, 1)
    }

    func testSecondaryClickAimsAtMouseAndNeverHoldsPrimaryButton() {
        let (_, session, messages) = harness()
        session.begin(.secondary, at: CGPoint(x: 0.2, y: 0.3))
        session.end(at: CGPoint(x: 0.7, y: 0.8))
        XCTAssertEqual(messages().last?.action, "rightClick")
        XCTAssertEqual(messages().last?.x, 0.7)
        XCTAssertFalse(messages().contains { $0.action == "leftDown" || $0.action == "leftUp" })
    }

    func testRevokedSecondaryReleaseCannotClickAfterControlReturns() {
        let (pointer, session, messages) = harness()
        session.begin(.secondary, at: CGPoint(x: 0.2, y: 0.3))
        pointer.canControl = { _ in false }
        pointer.releaseGesture()
        pointer.canControl = { _ in true }
        session.end(at: CGPoint(x: 0.7, y: 0.8))
        XCTAssertFalse(messages().contains { $0.action == "rightClick" })
    }

    func testSecondaryPressReservesPointerAgainstOtherDisplay() {
        let (pointer, session, messages) = harness()
        let other = HardwarePointerSession(pointer: pointer, displayID: 2)
        session.begin(.secondary, at: CGPoint(x: 0.2, y: 0.3))
        other.begin(.primary, at: CGPoint(x: 0.8, y: 0.9))
        other.end(at: CGPoint(x: 0.8, y: 0.9))
        session.end(at: CGPoint(x: 0.2, y: 0.3))
        XCTAssertFalse(messages().contains { $0.displayID == 2 })
        XCTAssertEqual(messages().filter { $0.action == "rightClick" }.count, 1)
    }

    func testCancelReleasesHeldButtonOnceAndRetiresLateMouseUp() {
        let (pointer, session, messages) = harness()
        var selected = false
        session.onSelectScreen = { selected = true }
        session.begin(.primary, at: CGPoint(x: 0.2, y: 0.3))
        pointer.canControl = { _ in false }
        session.cancel()
        pointer.canControl = { _ in true }
        session.move(to: CGPoint(x: 0.6, y: 0.7))
        session.end(at: CGPoint(x: 0.6, y: 0.7))
        XCTAssertEqual(messages().filter { $0.action == "leftUp" }.count, 1)
        XCTAssertEqual(messages().filter { $0.action == "leftDown" }.count, 1)
        XCTAssertFalse(selected)
    }

    func testHoverCannotInterruptDragOrCancelKeyboardDelivery() {
        let (pointer, session, messages) = harness()
        var focusChanges = 0
        session.beforeClick = { focusChanges += 1 }
        pointer.hoverPointer(token: session.motionToken, displayID: 1, at: CGPoint(x: 0.1, y: 0.2))
        XCTAssertEqual(focusChanges, 0)
        session.begin(.primary, at: CGPoint(x: 0.3, y: 0.4))
        let count = messages().count
        pointer.hoverPointer(token: UUID(), displayID: 2, at: CGPoint(x: 0.8, y: 0.9))
        XCTAssertEqual(messages().count, count)
        XCTAssertEqual(focusChanges, 1)
        session.cancel()
    }

    func testWheelPreservesBothAxesWithoutMouseButton() {
        let (pointer, session, messages) = harness()
        let location = CGPoint(x: 0.5, y: 0.6)
        for _ in 0..<3 {
            pointer.scrollPointer(token: session.motionToken, displayID: 1, at: location,
                                  delta: CGSize(width: 2.5, height: -10.25))
        }
        pointer.finishHardwareScroll(token: session.motionToken)
        let scroll = messages().filter { $0.action == "scroll" }
        XCTAssertEqual(scroll.reduce(0) { $0 + ($1.deltaX ?? 0) }, -7.5, accuracy: 0.001)
        XCTAssertEqual(scroll.reduce(0) { $0 + ($1.deltaY ?? 0) }, 30.75, accuracy: 0.001)
        XCTAssertFalse(messages().contains { $0.action == "leftDown" || $0.action == "leftUp" })
        XCTAssertTrue(messages().allSatisfy(\.isValid))
    }

    func testHoverOnSecondDisplayDrainsFirstDisplayScrollBeforeMoving() {
        let (pointer, first, messages) = harness()
        let second = UUID()
        pointer.scrollPointer(token: first.motionToken, displayID: 1,
                              at: CGPoint(x: 0.1, y: 0.2), delta: CGSize(width: 0, height: 100))
        pointer.hoverPointer(token: second, displayID: 2, at: CGPoint(x: 0.8, y: 0.9))
        let events = messages()
        let scroll = events.firstIndex { $0.action == "scroll" }
        let moved = events.firstIndex { $0.action == "move" && $0.displayID == 2 }
        XCTAssertNotNil(scroll)
        XCTAssertNotNil(moved)
        XCTAssertLessThan(scroll ?? 999, moved ?? -1)
    }

    func testOldViewCancellationCannotDiscardNewViewsMotion() {
        let (pointer, first, messages) = harness()
        let second = UUID()
        pointer.hoverPointer(token: first.motionToken, displayID: 1, at: CGPoint(x: 0.1, y: 0.2))
        pointer.hoverPointer(token: second, displayID: 2, at: CGPoint(x: 0.4, y: 0.5))
        pointer.hoverPointer(token: second, displayID: 2, at: CGPoint(x: 0.8, y: 0.9))
        pointer.cancelHardwareMotion(token: first.motionToken)
        pointer.finishHardwareScroll(token: second)
        XCTAssertEqual(messages().last?.displayID, 2)
        XCTAssertEqual(messages().last?.x, 0.8)
    }

    func testInvalidCoordinatesAndUnavailableControlSendNothing() {
        let (pointer, session, messages) = harness()
        session.begin(.primary, at: CGPoint(x: .nan, y: 0.5))
        session.begin(.secondary, at: CGPoint(x: -1, y: 0.5))
        pointer.canControl = { _ in false }
        session.begin(.primary, at: CGPoint(x: 0.5, y: 0.5))
        pointer.scrollPointer(token: session.motionToken, displayID: 1,
                              at: CGPoint(x: 0.5, y: 0.5), delta: CGSize(width: 0, height: 10))
        XCTAssertTrue(messages().isEmpty)
    }

    func testNativeRecognizersExcludeHandsAndWheelExcludesButtonDrags() {
        let view = HardwarePointerView()
        let indirect = NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)
        let recognizers = view.gestureRecognizers ?? []
        XCTAssertEqual(recognizers.count, 3)
        XCTAssertEqual(recognizers.first { $0 is HardwareButtonRecognizer }?.allowedTouchTypes, [indirect])
        XCTAssertEqual(recognizers.first { $0 is UIHoverGestureRecognizer }?.allowedTouchTypes, [indirect])
        let wheel = recognizers.compactMap { $0 as? UIPanGestureRecognizer }.first
        XCTAssertEqual(wheel?.allowedTouchTypes, [])
        XCTAssertEqual(wheel?.allowedScrollTypesMask, .all)
        view.endSession()
    }

    func testNativeHitRegionExcludesLetterboxAndEndedView() {
        let (pointer, _, _) = harness()
        let view = HardwarePointerView()
        view.frame = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        view.configure(pointer: pointer, displayID: 1, imageSize: CGSize(width: 2000, height: 1000),
                       beforeClick: {}, onSelectScreen: {})
        XCTAssertFalse(view.point(inside: CGPoint(x: 500, y: 100), with: nil))
        XCTAssertTrue(view.point(inside: CGPoint(x: 500, y: 500), with: nil))
        XCTAssertFalse(view.point(inside: CGPoint(x: 500, y: 900), with: nil))
        view.endSession()
        XCTAssertFalse(view.point(inside: CGPoint(x: 500, y: 500), with: nil))
    }

    func testSecondaryClickUsesAtomicRightClickAndNeverFallsBackWhenRefused() {
        let pointer = PointerInput()
        var messages: [DeskMessage] = []
        var allowSend = true
        pointer.canControl = { _ in true }
        pointer.isLinked = { true }
        pointer.send = { message in
            guard allowSend else { return false }
            messages.append(message)
            return true
        }
        pointer.supportsAtomicClicks = true
        let session = HardwarePointerSession(pointer: pointer, displayID: 1)
        XCTAssertTrue(session.begin(.secondary, at: CGPoint(x: 0.2, y: 0.3)))
        session.end(at: CGPoint(x: 0.7, y: 0.8))
        XCTAssertEqual(messages.map(\.action), ["move", "rightClick"])
        XCTAssertEqual(messages.last?.x, 0.7)

        pointer.supportsAtomicClicks = false
        messages.removeAll()
        pointer.placePointer(displayID: 1, at: CGPoint(x: 0.1, y: 0.1))
        XCTAssertTrue(session.begin(.secondary, at: CGPoint(x: 0.2, y: 0.2)))
        allowSend = false
        session.end(at: CGPoint(x: 0.9, y: 0.9))
        XCTAssertFalse(messages.contains { $0.action == "rightClick" })
    }

    func testBeginReturnsFalseWhenRejectedAndSceneDeactivationCancelsDrag() throws {
        let (pointer, session, _) = harness()
        XCTAssertFalse(session.begin(.primary, at: CGPoint(x: -1, y: 0.5)))
        pointer.canControl = { _ in false }
        XCTAssertFalse(session.begin(.primary, at: CGPoint(x: 0.5, y: 0.5)))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let (livePointer, _, messages) = harness()
        let view = HardwarePointerView()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        view.configure(pointer: livePointer, displayID: 1, imageSize: CGSize(width: 400, height: 400),
                       beforeClick: {}, onSelectScreen: {})
        window.addSubview(view)
        defer {
            view.endSession()
            view.removeFromSuperview()
            window.isHidden = true
        }
        XCTAssertTrue(view.session?.begin(.primary, at: CGPoint(x: 0.5, y: 0.5)) == true)
        NotificationCenter.default.post(name: UIScene.willDeactivateNotification, object: scene)
        XCTAssertNil(livePointer.activeDisplayID)
        XCTAssertEqual(messages().filter { $0.action == "leftUp" }.count, 1)
    }
}
