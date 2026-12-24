import XCTest
@testable import VisionDesk

@MainActor
final class ScreenContactTests: XCTestCase {
    typealias Hand = ScreenContacts<Int>
    let aim = CGPoint(x: 80, y: 110)
    private let hand = Hand()

    @discardableResult
    private func send(_ phase: Hand.Phase, _ t: Double, _ point: CGPoint? = nil, id: Int = 1,
                      mode: ScreenInteractionMode = .direct, generation: UInt64 = 5, allowed: Bool = true) -> Hand.Action {
        hand.accept(id: id, phase: phase, location: point ?? aim, at: t, mode: mode,
                    generation: generation, eligible: allowed)
    }

    func testQuickPinchUsesOriginalAimAndCompletesOnReleaseWithoutATimer() {
        XCTAssertEqual(send(.active, 0), .aim(aim))
        XCTAssertEqual(send(.active, 0.03, CGPoint(x: 84, y: 112)), .aim(aim))
        XCTAssertEqual(send(.ended, 0.08, CGPoint(x: 85, y: 107)), .tap(aim))
        XCTAssertEqual(send(.ended, 0.08), .ignore)
        XCTAssertNil(hand.finishCollection())
        send(.active, 0.13, CGPoint(x: 82, y: 108), id: 2)
        XCTAssertEqual(send(.ended, 0.2, id: 2), .tap(aim), "A nearby second click lets the Mac count a double click.")
        XCTAssertNil(hand.finishCollection())
        let next = CGPoint(x: 95, y: 110)
        send(.active, 0.23, next, id: 3)
        XCTAssertEqual(send(.ended, 0.3, next, id: 3), .tap(next), "Nearby controls remain independent.")
    }

    func testScrollStartsAtFirstTravelAndNeverTurnsIntoDrag() {
        send(.active, 1)
        let point = CGPoint(x: 80, y: 131)
        guard case let .pan(token, .scroll, start, _, delta, false) = send(.active, 1.05, point)
        else { return XCTFail("A quick pan should scroll") }
        XCTAssertEqual(delta.height, 21)
        XCTAssertEqual(start, aim)
        XCTAssertEqual(send(.ended, 1.8, point), .pan(token, .scroll, aim, point, delta, true))
    }

    func testHeldTravelDragsButStationaryLongPinchOnlyRightClicks() {
        send(.active, 1)
        let point = CGPoint(x: 100, y: 132)
        guard case let .pan(token, .direct, _, _, _, false) = send(.active, 1.3, point)
        else { return XCTFail("A held moving pinch should drag") }
        XCTAssertEqual(send(.cancelled, 1.31), .cancel(token))
        XCTAssertEqual(send(.ended, 1.32), .ignore)
        send(.active, 2, id: 2)
        XCTAssertEqual(send(.ended, 2.8, id: 2), .secondary(aim))
    }

    func testSlowScrollStaysAScrollEvenWhenItCrossesTheThresholdLate() {
        // 30 points per second reaches the 10-point threshold after the hold time has passed.
        for step in 0..<10 { send(.active, 1 + Double(step) / 30, CGPoint(x: aim.x, y: aim.y + CGFloat(step))) }
        guard case .pan(_, .scroll, _, _, _, false) = send(.active, 1.4, CGPoint(x: aim.x, y: aim.y + 12))
        else { return XCTFail("A hand that never held still must not press the Mac's mouse button") }
        XCTAssertNotNil(hand.finishCollection())
        // Ordinary tremor while holding is not travel, so a deliberate drag still drags.
        send(.active, 2, id: 2)
        send(.active, 2.15, CGPoint(x: aim.x + 3, y: aim.y - 3), id: 2)
        guard case .pan(_, .direct, _, _, _, false) = send(.active, 2.4, CGPoint(x: aim.x + 14, y: aim.y), id: 2)
        else { return XCTFail("Holding still and then moving should drag") }
    }

    func testReleaseJerkAfterAStillPinchStaysAClickAtTheOriginalAim() {
        send(.active, 1)
        send(.active, 1.35)
        XCTAssertEqual(send(.ended, 1.4, CGPoint(x: aim.x + 11, y: aim.y)), .tap(aim))
        send(.active, 2, id: 2)
        XCTAssertEqual(send(.ended, 2.8, CGPoint(x: aim.x + 11, y: aim.y), id: 2), .secondary(aim))
        // A quick flick that only the release reports is still a scroll, never a held button.
        send(.active, 3, id: 3)
        guard case .pan(_, .scroll, _, _, _, true) = send(.ended, 3.05, CGPoint(x: aim.x, y: aim.y + 40), id: 3)
        else { return XCTFail("A flick should scroll") }
    }

    func testAnInterruptedSystemGestureIsAbandonedOnceWithoutTouchingTheNextPinch() throws {
        send(.active, 1)
        guard case let .pan(token, .direct, _, _, _, false) = send(.active, 1.4, CGPoint(x: aim.x + 20, y: aim.y))
        else { return XCTFail() }
        let interrupted = hand.current
        XCTAssertEqual(hand.abandonCollection(interrupted), token, "The held Mac button must be released")
        XCTAssertNil(hand.abandonCollection(interrupted))
        send(.active, 2, id: 2)
        XCTAssertEqual(send(.ended, 2.05, id: 2), .tap(aim), "The next pinch works at once")

        // The usual order: the gesture completes, then the reset arrives while a new pinch is down.
        let completed = hand.current
        XCTAssertNil(hand.finishCollection())
        send(.active, 3, id: 3)
        XCTAssertNil(hand.abandonCollection(completed))
        XCTAssertNil(hand.abandonCollection((hand.current.collection, nil)))
        XCTAssertEqual(send(.ended, 3.05, id: 3), .tap(aim))
    }

    func testSecondHandAndInterruptedPinchesCannotTakeOver() {
        send(.active, 1)
        XCTAssertEqual(send(.active, 1.01, id: 2), .ignore)
        XCTAssertEqual(send(.ended, 1.04), .tap(aim))
        XCTAssertEqual(send(.active, 1.05, id: 2), .ignore)
        XCTAssertEqual(send(.ended, 1.06, id: 2), .ignore)
        send(.active, 2, id: 3)
        XCTAssertNotNil(hand.cancel())
        XCTAssertEqual(send(.active, 2.1, id: 3), .ignore)
        XCTAssertEqual(send(.ended, 2.2, id: 3), .ignore)
        XCTAssertEqual(send(.ended, 9, id: 4), .ignore)
    }

    func testStaleFrameLostGrantOrModeChangeCancelWithoutClick() {
        send(.active, 1)
        guard case .cancel = send(.ended, 1.05, generation: 6) else { return XCTFail() }
        send(.active, 2, id: 2)
        guard case .cancel = send(.ended, 2.1, id: 2, allowed: false) else { return XCTFail() }
        send(.active, 3, id: 3)
        guard case .cancel = send(.ended, 3.1, id: 3, mode: .pointer) else { return XCTFail() }
        send(.active, 4, id: 4, allowed: false)
        XCTAssertEqual(send(.ended, 4.1, id: 4), .ignore)
    }

    func testExplicitModesAndOutOfOrderInput() {
        for mode in [ScreenInteractionMode.interact, .scroll] {
            guard case let .pan(token, chosen, _, _, _, false) = send(.active, 5, mode: mode) else { return XCTFail() }
            XCTAssertEqual(chosen, mode)
            XCTAssertEqual(hand.finishCollection(), token)
        }
        send(.active, 6, mode: .pointer)
        guard case .pan(_, .pointer, _, _, _, true) = send(.ended, 6.1, .zero, mode: .pointer) else { return XCTFail() }
        send(.active, 7, id: 2)
        guard case .cancel = send(.ended, 6.9, id: 2) else { return XCTFail() }
        XCTAssertEqual(send(.active, .nan, id: 3), .ignore)
        XCTAssertEqual(send(.active, 8, CGPoint(x: CGFloat.infinity, y: 0), id: 4), .ignore)
    }

    func testThousandsOfQuickPinchesNeverDeferOrDuplicate() {
        let start = ProcessInfo.processInfo.systemUptime
        var clicks = 0
        for i in 0..<10_000 {
            let t = Double(i) * 0.2
            send(.active, t, id: i)
            if case .tap = send(.ended, t + 0.08, id: i) { clicks += 1 }
            if case .tap = send(.ended, t + 0.08, id: i) { clicks += 1 }
            _ = hand.finishCollection()
        }
        XCTAssertEqual(clicks, 10_000)
        print("VISIONDESK_CONTACTS received=10000 clicks=\(clicks) elapsedMs=\((ProcessInfo.processInfo.systemUptime - start) * 1000)")
    }
}
