import CoreGraphics
import DeskCore
import Foundation
import XCTest
@testable import VisionDesk

@MainActor
final class DirectPointerTests: XCTestCase {
    func testUnifiedOrdinaryPanScrollsWithoutHoldingAMouseButton() {
        let (input, messages) = pointer()
        let token = UUID(), start = CGPoint(x: 0.4, y: 0.4)
        let mode = ScreenGesturePolicy.panMode(holdRecognized: false)
        input.updateGesture(token: token, displayID: 1, mode: mode,
                            start: start, point: start, translation: .zero)
        input.finishGesture(token: token, displayID: 1, mode: mode,
                            start: start, point: CGPoint(x: 0.4, y: 0.6),
                            translation: CGSize(width: 0, height: 100))
        XCTAssertTrue(messages().contains { $0.action == "scroll" })
        XCTAssertFalse(messages().contains { $0.action == "leftDown" || $0.action == "leftUp" })
        XCTAssertNil(input.activeDisplayID)
    }

    func testUnifiedRecognizedHoldDragsAndReleasesAfterRevocation() {
        let (input, messages) = pointer()
        let token = UUID(), start = CGPoint(x: 0.4, y: 0.4)
        let mode = ScreenGesturePolicy.panMode(holdRecognized: true)
        input.updateGesture(token: token, displayID: 1, mode: mode,
                            start: start, point: CGPoint(x: 0.4, y: 0.6),
                            translation: CGSize(width: 0, height: 100))
        input.canControl = { _ in false }
        input.cancelGesture(token: token)
        input.finishGesture(token: token, displayID: 1, mode: mode,
                            start: start, point: start, translation: .zero)
        XCTAssertEqual(messages().filter { $0.action == "leftDown" }.count, 1)
        XCTAssertEqual(messages().filter { $0.action == "leftUp" }.count, 1)
        XCTAssertFalse(messages().contains { $0.action == "scroll" })
        XCTAssertNil(input.activeDisplayID)
    }

    func testTrackpadReversalLeavesEveryEdgeWithoutUnwindingOvershoot() {
        // Each stroke overshoots a horizontal and vertical edge before reversing. All
        // callbacks share one actor turn, so correctness cannot depend on a wire flush.
        let cases: [(origin: CGPoint, start: CGPoint, outside: CGPoint, reversed: CGPoint)] = [
            (CGPoint(x: 0.95, y: 0.05), CGPoint(x: 0.4, y: 0.6),
             CGPoint(x: 0.8, y: 0.2), CGPoint(x: 0.75, y: 0.25)),
            (CGPoint(x: 0.05, y: 0.95), CGPoint(x: 0.6, y: 0.4),
             CGPoint(x: 0.2, y: 0.8), CGPoint(x: 0.25, y: 0.75))
        ]
        for item in cases {
            let (input, messages) = pointer()
            input.placePointer(displayID: 1, at: item.origin)
            let token = UUID()
            input.updateGesture(token: token, displayID: 1, mode: .pointer,
                                start: item.start, point: item.start, translation: .zero)
            input.updateGesture(token: token, displayID: 1, mode: .pointer,
                                start: item.start, point: item.outside, translation: .zero)
            input.finishGesture(token: token, displayID: 1, mode: .pointer,
                                start: item.start, point: item.reversed, translation: .zero)
            XCTAssertEqual(messages().last?.x ?? -1, item.origin.x, accuracy: 0.000001)
            XCTAssertEqual(messages().last?.y ?? -1, item.origin.y, accuracy: 0.000001)
            XCTAssertFalse(messages().contains { $0.action == "leftDown" || $0.action == "leftUp" })
        }
    }

    func testTrackpadRepeatedTravelBeyondPortraitPictureDoesNotAccumulateEdgeDebt() {
        let (input, messages) = pointer()
        input.placePointer(displayID: 1, at: CGPoint(x: 0.9, y: 0.5))
        let token = UUID(), start = CGPoint(x: 0.5, y: 0.5)
        for x in [0.5, 0.9, 1.2] {
            input.updateGesture(token: token, displayID: 1, mode: .pointer,
                                start: start, point: CGPoint(x: x, y: 0.5), translation: .zero)
        }
        input.finishGesture(token: token, displayID: 1, mode: .pointer,
                            start: start, point: CGPoint(x: 1.15, y: 0.5), translation: .zero)
        XCTAssertEqual(messages().last?.x ?? -1, 0.95, accuracy: 0.000001,
                       "Reversing five percent must move inward even while the hand remains outside the picture")
        XCTAssertEqual(messages().last?.y, 0.5)
    }

    func testTrackpadStrokeCanContinueBeyondPortraitPictureEdge() throws {
        let size = CGSize(width: 500, height: 1000)
        let image = CGSize(width: 1000, height: 2000)
        let start = CGPoint(x: 0.9, y: 0.5)
        let location = CGPoint(x: 650, y: 500) // +40% hand travel from x=450
        let point = try XCTUnwrap(ScreenGesturePolicy.gesturePoint(location, in: size,
                                                                   image: image, mode: .pointer))
        XCTAssertEqual(point.x, 1.3, accuracy: 0.000001)
        let (input, messages) = pointer()
        input.placePointer(displayID: 1, at: CGPoint(x: 0.2, y: 0.5))
        let token = UUID()
        input.updateGesture(token: token, displayID: 1, mode: .pointer,
                            start: start, point: start, translation: .zero)
        input.finishGesture(token: token, displayID: 1, mode: .pointer,
                            start: start, point: point, translation: CGSize(width: 200, height: 0))
        XCTAssertEqual(messages().last?.x ?? -1, 0.6, accuracy: 0.000001)
        XCTAssertFalse(messages().contains { $0.action == "leftDown" || $0.action == "leftUp" })
        XCTAssertTrue(messages().allSatisfy { (0...1).contains($0.x ?? 0) && (0...1).contains($0.y ?? 0) })
        for mode in [ScreenInteractionMode.direct, .interact, .scroll] {
            let absolute = try XCTUnwrap(ScreenGesturePolicy.gesturePoint(location, in: size,
                                                                        image: image, mode: mode))
            XCTAssertEqual(absolute.x, 1, "Absolute gestures remain confined to the display")
        }
    }

    private func pointer() -> (PointerInput, () -> [DeskMessage]) {
        let input = PointerInput()
        var messages: [DeskMessage] = []
        input.canControl = { _ in true }
        input.isLinked = { true }
        input.send = { messages.append($0); return true }
        return (input, { messages })
    }

    func testCollapsedImageRectCannotYieldACornerClick() {
        let tiny = CGSize(width: CGFloat.leastNonzeroMagnitude, height: CGFloat.leastNonzeroMagnitude)
        let huge = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        XCTAssertNil(DisplayGeometry.normalized(.zero, in: tiny, image: huge, clampToImage: true))
        XCTAssertNil(DisplayGeometry.normalized(.zero, in: huge, image: tiny, clampToImage: true))
    }

    func testTrackpadRepositioningContinuesFromLastPointerWithoutWarping() {
        let (input, messages) = pointer()
        input.placePointer(displayID: 1, at: CGPoint(x: 0.8, y: 0.7))
        let token = UUID(), start = CGPoint(x: 0.2, y: 0.2)
        input.updateGesture(token: token, displayID: 1, mode: .pointer,
                            start: start, point: start, translation: .zero)
        XCTAssertEqual(messages().last?.x ?? -1, 0.8, accuracy: 0.000001)
        XCTAssertEqual(messages().last?.y ?? -1, 0.7, accuracy: 0.000001)
        input.finishGesture(token: token, displayID: 1, mode: .pointer,
                            start: start, point: CGPoint(x: 0.25, y: 0.3), translation: .zero)
        XCTAssertEqual(messages().last?.x ?? -1, 0.85, accuracy: 0.000001)
        XCTAssertEqual(messages().last?.y ?? -1, 0.8, accuracy: 0.000001)
        XCTAssertFalse(messages().contains { $0.action == "leftDown" || $0.action == "leftUp" })
    }

    func testTrackpadRelativeMovementClampsToDisplayEdges() {
        let (input, messages) = pointer()
        input.placePointer(displayID: 1, at: CGPoint(x: 0.95, y: 0.05))
        let token = UUID(), start = CGPoint(x: 0.4, y: 0.6)
        input.updateGesture(token: token, displayID: 1, mode: .pointer,
                            start: start, point: start, translation: .zero)
        input.finishGesture(token: token, displayID: 1, mode: .pointer,
                            start: start, point: CGPoint(x: 0.8, y: 0.2), translation: .zero)
        XCTAssertEqual(messages().last?.x, 1)
        XCTAssertEqual(messages().last?.y, 0)
    }

    func testTrackpadReversesImmediatelyAfterReachingAnEdge() {
        let (input, messages) = pointer()
        input.placePointer(displayID: 1, at: CGPoint(x: 0.9, y: 0.1))
        let token = UUID(), start = CGPoint(x: 0.5, y: 0.5)
        input.updateGesture(token: token, displayID: 1, mode: .pointer, start: start,
                            point: CGPoint(x: 1.1, y: -0.1), translation: .zero)
        input.finishGesture(token: token, displayID: 1, mode: .pointer, start: start,
                            point: CGPoint(x: 1.05, y: -0.05), translation: .zero)
        XCTAssertEqual(messages().last?.x ?? -1, 0.95, accuracy: 0.000001)
        XCTAssertEqual(messages().last?.y ?? -1, 0.05, accuracy: 0.000001)
        XCTAssertTrue(messages().allSatisfy { $0.action == "move" && $0.isValid })
    }

    func testLosingOrCancelledPinchCannotPressAfterWinnerFinishes() {
        let (input, messages) = pointer()
        let owner = UUID(), rival = UUID(), cancelled = UUID()
        let point = CGPoint(x: 0.5, y: 0.5)
        func sample(_ token: UUID, display: UInt32) {
            input.updateGesture(token: token, displayID: display, mode: .direct,
                                start: point, point: point, translation: .zero)
        }
        sample(owner, display: 1)
        sample(rival, display: 2)
        input.cancelGesture(token: cancelled)
        input.endGesture(token: owner)
        sample(rival, display: 2)
        sample(cancelled, display: 1)
        XCTAssertEqual(messages().compactMap(\.action), ["move", "leftDown", "leftUp"])
        XCTAssertNil(input.activeDisplayID)
    }

    func testNegotiatedClickUsesExactlyOneMessageAndNeverLeavesAHeldButton() throws {
        let (input, messages) = pointer()
        input.supportsAtomicClicks = true
        let first = CGPoint(x: 0.125, y: 0.75)
        input.directTapClick(displayID: 1, at: first)
        input.tapClick(displayID: 1, at: CGPoint(x: 0.5, y: 0.25))
        XCTAssertEqual(messages().map(\.action), ["primaryClick", "primaryClick"])
        XCTAssertTrue(messages().allSatisfy { $0.isValid && $0.x == 0.125 && $0.y == 0.75 })
        XCTAssertNil(input.activeDisplayID)
        input.releaseGesture()
        input.canControl = { _ in false }
        input.directTapClick(displayID: 1, at: first)
        XCTAssertEqual(messages().count, 2)
        let (legacy, existingMessages) = pointer()
        legacy.directTapClick(displayID: 1, at: first)
        XCTAssertTrue(existingMessages().count >= 3)
        XCTAssertEqual(existingMessages().last?.action, "leftUp")
        print("Tap messages, legacy and negotiated", existingMessages().count, messages().count / 2)
    }

    func testSecondaryAndDoubleClickUseOneMessageAndNeverFallBackToAnOldTarget() {
        let (input, messages) = pointer()
        input.supportsAtomicClicks = true
        let point = CGPoint(x: 0.25, y: 0.5)
        input.directSecondaryClick(displayID: 2, at: point)
        input.click(displayID: 2, action: "doubleClick")
        XCTAssertEqual(messages().map(\.action), ["rightClick", "doubleClick"])
        XCTAssertTrue(messages().allSatisfy { $0.isValid && $0.displayID == 2 && $0.x == 0.25 && $0.y == 0.5 })
        input.directSecondaryClick(displayID: 2, at: .zero) { input.canControl = { _ in false } }
        XCTAssertEqual(messages().count, 2)
        let (legacy, legacyMessages) = pointer()
        legacy.directSecondaryClick(displayID: 1, at: point)
        XCTAssertEqual(legacyMessages().map(\.action), ["move", "rightClick"])
        var refused = [String]()
        legacy.send = { refused.append($0.action ?? ""); return false }
        legacy.directSecondaryClick(displayID: 1, at: .zero)
        XCTAssertEqual(refused, ["move"])
        let (missing, _) = pointer()
        missing.supportsAtomicClicks = true
        missing.send = { _ in false }
        missing.directSecondaryClick(displayID: 1, at: point)
        XCTAssertFalse(missing.hasPosition(displayID: 1))
    }

    func testFirstTapAimsAndClicksAndNextTapRetargets() {
        let (input, messages) = pointer()
        for point in [CGPoint(x: 0.2, y: 0.3), CGPoint(x: 0.8, y: 0.7)] {
            input.directTapClick(displayID: 1, at: point)
            let pressAndRelease = messages().filter { $0.action == "leftDown" || $0.action == "leftUp" }.suffix(2)
            XCTAssertEqual(pressAndRelease.map(\.action), ["leftDown", "leftUp"])
            XCTAssertTrue(pressAndRelease.allSatisfy { $0.x == Double(point.x) && $0.y == Double(point.y) })
            XCTAssertEqual(messages().last(where: { $0.action == "move" })?.x, Double(point.x))
        }
        XCTAssertNil(input.activeDisplayID)
    }

    func testInvalidAndRevokedTapsSendNothing() {
        let (input, messages) = pointer()
        for point in [CGPoint(x: -0.1, y: 0.5), CGPoint(x: .nan, y: 0.5), CGPoint(x: 0.5, y: 1.1)] {
            input.directTapClick(displayID: 1, at: point)
        }
        input.canControl = { _ in false }
        input.directTapClick(displayID: 1, at: CGPoint(x: 0.5, y: 0.5))
        XCTAssertTrue(messages().isEmpty)
    }

    func testTapCannotStealAnyActiveGesture() {
        for mode in ScreenInteractionMode.allCases {
            let (input, messages) = pointer()
            let token = UUID(), point = CGPoint(x: 0.2, y: 0.3)
            input.updateGesture(token: token, displayID: 1, mode: mode,
                                start: point, point: point, translation: .zero)
            let count = messages().count
            input.directTapClick(displayID: 1, at: point)
            input.directTapClick(displayID: 2, at: point)
            input.click(displayID: 1, action: "rightClick")
            input.click(displayID: 1, action: "doubleClick")
            input.placePointer(displayID: 1, at: CGPoint(x: 0.9, y: 0.9))
            XCTAssertEqual(messages().count, count)
            XCTAssertEqual(input.activeDisplayID, 1)
            input.cancelGesture(token: token)
        }
    }

    func testDirectDragCancellationReleasesEvenAfterControlExpires() {
        let (input, messages) = pointer()
        let token = UUID(), point = CGPoint(x: 0.2, y: 0.3)
        input.updateGesture(token: token, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        input.canControl = { _ in false }
        input.cancelGesture(token: token)
        input.cancelGesture(token: token)
        XCTAssertEqual(messages().filter { $0.action == "leftDown" }.count, 1)
        XCTAssertEqual(messages().filter { $0.action == "leftUp" }.count, 1)
        XCTAssertNil(input.activeDisplayID)
    }

    func testDirectDragReleasesOnceAndLateCallbacksCannotPressAgain() {
        let (input, messages) = pointer()
        let token = UUID(), point = CGPoint(x: 0.2, y: 0.3)
        input.updateGesture(token: token, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        input.finishGesture(token: token, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        input.finishGesture(token: token, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        input.updateGesture(token: token, displayID: 1, mode: .direct,
                            start: point, point: point, translation: .zero)
        XCTAssertEqual(messages().filter { $0.action == "leftDown" }.count, 1)
        XCTAssertEqual(messages().filter { $0.action == "leftUp" }.count, 1)
        XCTAssertNil(input.activeDisplayID)
        XCTAssertTrue(ScreenGesturePolicy.tapClicks(in: .direct))
        XCTAssertGreaterThan(ScreenGesturePolicy.panMinimumDistance(for: .direct), 0)
    }

    func testPlacePointerCancelsPendingHoverAndResetsDeduplication() async throws {
        let (input, messages) = pointer()
        let token = UUID()
        input.hoverPointer(token: token, displayID: 1, at: CGPoint(x: 0.1, y: 0.1))
        input.hoverPointer(token: token, displayID: 1, at: CGPoint(x: 0.2, y: 0.2))
        input.placePointer(displayID: 1, at: CGPoint(x: 0.5, y: 0.5))
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(messages().last?.x ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(messages().last?.y ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertFalse(messages().contains { $0.x == 0.2 })
        input.hoverPointer(token: token, displayID: 1, at: CGPoint(x: 0.1, y: 0.1))
        XCTAssertEqual(messages().last?.x ?? -1, 0.1, accuracy: 1e-9,
                       "Resetting coalescer avoids suppressing a hover back to the previous point.")
    }

    func testClickResetsCoalescerAcrossDisplays() {
        let (input, messages) = pointer()
        input.supportsAtomicClicks = true
        input.placePointer(displayID: 1, at: CGPoint(x: 0.3, y: 0.3))
        let token = UUID()
        input.hoverPointer(token: token, displayID: 2, at: CGPoint(x: 0.8, y: 0.8))
        input.click(displayID: 1, action: "rightClick")
        let before = messages().count
        input.hoverPointer(token: token, displayID: 2, at: CGPoint(x: 0.8, y: 0.8))
        XCTAssertEqual(messages().count, before + 1)
    }

    func testStaleDisplayPendingScrollDoesNotBlockHealthyDisplayAndReleasesStaleDrag() {
        let (input, messages) = pointer()
        var fresh: Set<UInt32> = [1, 2]
        input.canControl = { fresh.contains($0) }
        let first = UUID(), second = UUID()
        input.scrollPointer(token: first, displayID: 1, at: CGPoint(x: 0.2, y: 0.2), delta: CGSize(width: 0, height: 100))
        for _ in 0..<8 {
            input.scrollPointer(token: first, displayID: 1, at: CGPoint(x: 0.2, y: 0.2), delta: CGSize(width: 0, height: 500))
        }
        fresh.remove(1)
        input.hoverPointer(token: second, displayID: 2, at: CGPoint(x: 0.7, y: 0.7))
        XCTAssertEqual(messages().last?.displayID, 2)
        XCTAssertEqual(messages().last?.action, "move")

        fresh = [1, 2]
        input.updateGesture(token: UUID(), displayID: 1, mode: .direct,
                            start: CGPoint(x: 0.4, y: 0.4), point: CGPoint(x: 0.4, y: 0.4), translation: .zero)
        fresh.remove(1)
        XCTAssertTrue(input.prepareKeyboardInput(displayID: 2))
        XCTAssertNil(input.activeDisplayID)
        XCTAssertEqual(messages().last?.action, "leftUp")
        XCTAssertEqual(messages().last?.displayID, 1)

        fresh = [1]
        input.updateGesture(token: UUID(), displayID: 1, mode: .direct,
                            start: CGPoint(x: 0.4, y: 0.4), point: CGPoint(x: 0.4, y: 0.4), translation: .zero)
        fresh = []
        XCTAssertFalse(input.prepareKeyboardInput(displayID: 2))
        XCTAssertNil(input.activeDisplayID)
        XCTAssertEqual(messages().filter { $0.action == "leftUp" }.count, 2)
    }
}
