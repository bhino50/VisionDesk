import Combine
import CoreGraphics
import DeskCore
import Foundation
import XCTest
@testable import VisionDesk

@MainActor
final class DeskWindowRegistryTests: XCTestCase {
    func testBatchWaitsForEachAnchorAndSkipsCancelledSiblings() async throws {
        let registry = DeskWindowRegistry(activate: { _ in }, destroy: { _ in })
        var created: [UInt32] = []
        registry.openDisplays([1, 2, 3, 4]) { created.append($0) }
        registry.openDisplays([1, 2]) { created.append($0) }
        XCTAssertEqual(created, [1])
        registry.register(.display(1), owner: UUID(), sessionID: "first", openingToken: registry.openingToken(for: .display(1)))
        try await Loopback.waitUntil { created.count == 2 }
        XCTAssertEqual(created, [1, 2])
        let token = try XCTUnwrap(registry.openingToken(for: .display(2)))
        registry.creationFailed(.display(2), token: token)
        XCTAssertEqual(created, [1, 2, 3])
        XCTAssertNotNil(registry.message)
        registry.closeAllDisplays()
        XCTAssertFalse(registry.register(.display(3), owner: UUID(), sessionID: "late"))
        XCTAssertEqual(created, [1, 2, 3])
        registry.openDisplays([4]) { created.append($0) }
        XCTAssertEqual(created, [1, 2, 3, 4])
    }

    func testRapidRepeatedDisplayOpensReserveExactlyOneCreation() {
        var time: TimeInterval = 0, created = 0
        let registry = DeskWindowRegistry(now: { time })
        for _ in 0..<20 { registry.open(.display(7)) { created += 1 } }
        XCTAssertEqual(created, 1)
        time = 6
        registry.open(.display(7)) { created += 1 }
        XCTAssertEqual(created, 2, "A native creation failure must remain recoverable.")
    }

    func testExistingScreenAndOverviewAreActivatedRatherThanRecreated() {
        var activations: [String] = [], created = 0
        let registry = DeskWindowRegistry(activate: { activations.append($0) })
        let owner = UUID()
        XCTAssertTrue(registry.register(.display(7), owner: owner, sessionID: "screen-7"))
        XCTAssertTrue(registry.register(.overview, owner: UUID(), sessionID: "overview"))
        for _ in 0..<10 {
            registry.open(.display(7)) { created += 1 }
            registry.open(.overview) { created += 1 }
        }
        XCTAssertEqual(created, 0)
        XCTAssertEqual(activations.filter { $0 == "screen-7" }.count, 10)
        XCTAssertEqual(activations.filter { $0 == "overview" }.count, 10)
        XCTAssertEqual(registry.openDisplayCount, 1)
    }

    func testDuplicateRestoredSceneIsClosedWithoutLosingOriginalOwnership() {
        var destroyed: [String] = [], activated: [String] = []
        let registry = DeskWindowRegistry(activate: { activated.append($0) }, destroy: { destroyed.append($0) })
        let original = UUID(), duplicate = UUID()
        registry.register(.display(7), owner: original, sessionID: "original")
        XCTAssertFalse(registry.register(.display(7), owner: duplicate, sessionID: "duplicate"))
        XCTAssertEqual(destroyed, ["duplicate"])
        XCTAssertEqual(activated, ["original"])
        registry.unregister(.display(7), owner: duplicate)
        XCTAssertTrue(registry.isOpen(7))
        XCTAssertEqual(registry.entries[.display(7)]?.owner, original)
    }

    func testCloseAllPreservesOverviewAndReopeningWaitsForNativeClosure() {
        var destroyed: [String] = [], created = 0
        let registry = DeskWindowRegistry(activate: { _ in XCTFail("Reactivated a closing window") },
                                          destroy: { destroyed.append($0) })
        let first = UUID(), second = UUID()
        registry.register(.overview, owner: UUID(), sessionID: "overview")
        registry.register(.display(1), owner: first, sessionID: "one")
        registry.register(.display(2), owner: second, sessionID: "two")
        registry.closeAllDisplays()
        registry.closeAllDisplays()
        XCTAssertEqual(destroyed.sorted(), ["one", "two"])
        XCTAssertNotNil(registry.entries[.overview])
        registry.open(.display(1)) { created += 1 }
        XCTAssertEqual(created, 0, "A scene still closing must not be duplicated.")
        registry.unregister(.display(1), owner: first)
        registry.unregister(.display(2), owner: second)
        XCTAssertEqual(registry.openDisplayCount, 0)
        registry.open(.display(1)) { created += 1 }
        XCTAssertEqual(created, 1)
    }

    func testCloseAllCancelsPendingDisplayOpenAndRejectsItsLateScene() {
        var destroyed: [String] = [], created = 0
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        registry.open(.overview) {}
        let overviewToken = registry.openingToken(for: .overview)
        registry.open(.display(7)) { created += 1 }
        XCTAssertNotNil(registry.openingToken(for: .display(7)))
        XCTAssertTrue(registry.hasDisplayWindowsOrOpenings)

        registry.closeAllDisplays()

        XCTAssertNil(registry.openingToken(for: .display(7)))
        XCTAssertFalse(registry.hasDisplayWindowsOrOpenings)
        XCTAssertEqual(registry.openingToken(for: .overview), overviewToken)
        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "late"))
        XCTAssertEqual(destroyed, ["late"])
        XCTAssertFalse(registry.isOpen(7))
        registry.open(.display(7)) { created += 1 }
        XCTAssertEqual(created, 2)
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "explicit-reopen", openingToken: registry.openingToken(for: .display(7))))
        XCTAssertTrue(registry.isOpen(7))
    }

    func testCloseAllHandlesRegisteredAndPendingDisplaysWithoutClosingOverview() {
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        let owner = UUID()
        registry.register(.overview, owner: UUID(), sessionID: "overview")
        registry.register(.display(1), owner: owner, sessionID: "registered")
        registry.open(.display(2)) {}

        registry.closeAllDisplays()

        XCTAssertTrue(registry.isOpen(1), "Keep closing reservations until native closure.")
        XCTAssertFalse(registry.register(.display(2), owner: UUID(), sessionID: "late-pending"))
        XCTAssertEqual(Set(destroyed), ["registered", "late-pending"])
        XCTAssertNotNil(registry.entries[.overview])
        registry.unregister(.display(1), owner: owner)
        XCTAssertEqual(registry.openDisplayCount, 0)
    }

    func testRejectedPendingSceneCannotClaimAnExplicitReopenBeforeItDisconnects() {
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        let oldOwner = UUID(), replacementOwner = UUID()
        registry.open(.display(7)) {}
        registry.closeAllDisplays()
        XCTAssertFalse(registry.register(.display(7), owner: oldOwner, sessionID: "closing-old"))

        registry.open(.display(7)) {}
        let replacementOpening = registry.openingToken(for: .display(7))
        XCTAssertFalse(registry.register(.display(7), owner: oldOwner, sessionID: "closing-old"))
        XCTAssertEqual(registry.openingToken(for: .display(7)), replacementOpening)
        XCTAssertTrue(registry.register(.display(7), owner: replacementOwner, sessionID: "replacement", openingToken: registry.openingToken(for: .display(7))))
        XCTAssertEqual(destroyed, ["closing-old"])

        registry.sceneDisconnected("closing-old")
        XCTAssertEqual(registry.entries[.display(7)]?.owner, replacementOwner)
        registry.unregister(.display(7), owner: replacementOwner)
        registry.open(.display(7)) {}
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "closing-old", openingToken: registry.openingToken(for: .display(7))),
                      "A completed native disconnect releases the rejected-session record.")
    }

    func testCancelledOpeningFirstArrivalCannotConsumeExplicitReopen() throws {
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        registry.open(.display(7)) {}
        let original = try XCTUnwrap(registry.openingToken(for: .display(7)))
        registry.closeAllDisplays()
        registry.open(.display(7)) {}
        let replacement = try XCTUnwrap(registry.openingToken(for: .display(7)))
        XCTAssertNotEqual(original, replacement)

        // Unlike the older rejected-session regression, this native session has never
        // appeared before. Only its carried request identity can prove it is obsolete.
        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "late-first-arrival",
                                         openingToken: original))
        XCTAssertEqual(registry.openingToken(for: .display(7)), replacement)
        XCTAssertEqual(destroyed, ["late-first-arrival"])
        XCTAssertFalse(registry.isOpen(7))
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "explicit-new",
                                        openingToken: replacement))
        XCTAssertEqual(registry.entries[.display(7)]?.sessionID, "explicit-new")
    }

    func testInitialUntypedAnchorWaitsForActivityWithoutDestroyingRequestedScene() throws {
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        let owner = UUID()
        registry.open(.display(7)) {}
        let token = try XCTUnwrap(registry.openingToken(for: .display(7)))
        XCTAssertFalse(registry.register(.display(7), owner: owner, sessionID: "restored-value"))
        XCTAssertTrue(destroyed.isEmpty)
        XCTAssertEqual(registry.openingToken(for: .display(7)), token)
        XCTAssertTrue(registry.register(.display(7), owner: owner, sessionID: "restored-value", openingToken: token))
        XCTAssertNil(registry.openingToken(for: .display(7)))
    }

    func testOldUntaggedSceneCanRestoreWithoutPendingCreation() {
        let registry = DeskWindowRegistry()
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "previous-version"))
        XCTAssertTrue(registry.isOpen(7))
    }

    func testExpiredOpeningCannotWinTheRetryReservation() throws {
        var time: TimeInterval = 0
        let registry = DeskWindowRegistry(now: { time }, destroy: { _ in })
        registry.open(.display(7)) {}
        let old = try XCTUnwrap(registry.openingToken(for: .display(7)))
        time = 6
        registry.open(.display(7)) {}
        let current = try XCTUnwrap(registry.openingToken(for: .display(7)))
        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "late-expired", openingToken: old))
        XCTAssertEqual(registry.openingToken(for: .display(7)), current)
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "retry", openingToken: current))
    }

    func testDragReopenHasIdentityWithoutReservingOrActivatingOtherWindow() throws {
        var activated: [String] = []
        let registry = DeskWindowRegistry(activate: { activated.append($0) }, destroy: { _ in })
        registry.open(.display(7)) {}
        let old = try XCTUnwrap(registry.openingToken(for: .display(7)))
        registry.closeAllDisplays()
        let drag = registry.reserveDragOpening(.display(7))
        XCTAssertNotEqual(old, drag)
        XCTAssertNil(registry.openingToken(for: .display(7)), "A drag is not a pending native creation.")
        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "old", openingToken: old))
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "drag", openingToken: drag))
        XCTAssertNotEqual(registry.reserveDragOpening(.display(7)), drag,
                          "A drag of an existing screen still needs its own cancellable identity.")
        XCTAssertTrue(activated.isEmpty, "Creating a drag provider must not change native focus.")
    }

    func testDelayedDragOfExistingScreenCannotReopenAfterCloseAll() {
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        registry.register(.display(7), owner: UUID(), sessionID: "existing")
        let drag = registry.reserveDragOpening(.display(7))
        registry.closeAllDisplays()
        registry.sceneDisconnected("existing")

        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "late-drag", openingToken: drag))
        XCTAssertFalse(registry.isOpen(7))
        XCTAssertEqual(destroyed, ["existing", "late-drag"])
    }

    func testAbandonedDragDoesNotSwallowImmediateButtonOpen() {
        let registry = DeskWindowRegistry()
        let drag = registry.reserveDragOpening(.display(7))
        XCTAssertFalse(registry.hasDisplayWindowsOrOpenings)
        var creations = 0
        registry.open(.display(7)) { creations += 1 }
        XCTAssertEqual(creations, 1)
        let current = registry.openingToken(for: .display(7))
        XCTAssertNotNil(current)
        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "obsolete-drag", openingToken: drag))
        XCTAssertEqual(registry.openingToken(for: .display(7)), current)
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "button", openingToken: current))
    }

    func testAbandonedDragDoesNotCancelAlreadyPendingButtonOpen() throws {
        let registry = DeskWindowRegistry()
        registry.open(.display(7)) {}
        let button = try XCTUnwrap(registry.openingToken(for: .display(7)))
        _ = registry.reserveDragOpening(.display(7))
        XCTAssertEqual(registry.openingToken(for: .display(7)), button)
        XCTAssertTrue(registry.register(.display(7), owner: UUID(), sessionID: "button", openingToken: button))
    }

    func testActivatingAcceptedDragWindowDoesNotRetireItsAnchor() {
        var destroyed: [String] = [], activated: [String] = []
        let registry = DeskWindowRegistry(activate: { activated.append($0) }, destroy: { destroyed.append($0) })
        let owner = UUID(), drag = registry.reserveDragOpening(.display(7))
        XCTAssertTrue(registry.register(.display(7), owner: owner, sessionID: "drag", openingToken: drag))
        registry.open(.display(7)) { XCTFail("Existing scene must be activated.") }
        XCTAssertTrue(registry.register(.display(7), owner: owner, sessionID: "drag", openingToken: drag))
        XCTAssertEqual(activated, ["drag"])
        XCTAssertTrue(destroyed.isEmpty)
    }

    func testRetiredDragActivityCannotDestroyExistingRegisteredOwner() throws {
        var destroyed: [String] = [], activated: [String] = []
        let registry = DeskWindowRegistry(activate: { activated.append($0) }, destroy: { destroyed.append($0) })
        let owner = UUID()
        registry.open(.display(7)) {}
        let accepted = try XCTUnwrap(registry.openingToken(for: .display(7)))
        XCTAssertTrue(registry.register(.display(7), owner: owner, sessionID: "live", openingToken: accepted))
        let delayedDrag = registry.reserveDragOpening(.display(7))
        registry.open(.display(7)) { XCTFail("The existing scene must be activated.") }

        // The delayed activity is obsolete, but UIKit may deliver it to the same
        // existing scene that the newer button action intentionally activated.
        XCTAssertTrue(registry.register(.display(7), owner: owner, sessionID: "live", openingToken: delayedDrag))
        XCTAssertEqual(registry.entries[.display(7)]?.owner, owner)
        XCTAssertEqual(activated, ["live"])
        XCTAssertTrue(destroyed.isEmpty)
        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "new-cancelled", openingToken: delayedDrag))
        XCTAssertEqual(destroyed, ["new-cancelled"], "Only a genuinely new cancelled scene is destroyed.")

        registry.closeAllDisplays()
        registry.sceneDisconnected("live")
        _ = registry.reserveDragOpening(.display(7))
        XCTAssertFalse(registry.register(.display(7), owner: UUID(), sessionID: "old-accepted", openingToken: accepted),
                       "Ignoring the stale activity must preserve the accepted identity for Close All cancellation.")
    }

    func testRejectedDuplicateCannotClaimAReplacementOpeningBeforeDisconnect() {
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(activate: { _ in }, destroy: { destroyed.append($0) })
        let owner = UUID(), duplicateOwner = UUID()
        registry.register(.display(1), owner: owner, sessionID: "original")
        XCTAssertFalse(registry.register(.display(1), owner: duplicateOwner, sessionID: "duplicate"))
        registry.sceneDisconnected("original")
        registry.open(.display(1)) {}
        XCTAssertFalse(registry.register(.display(1), owner: duplicateOwner, sessionID: "duplicate"))
        XCTAssertTrue(registry.register(.display(1), owner: UUID(), sessionID: "replacement", openingToken: registry.openingToken(for: .display(1))))
        XCTAssertEqual(destroyed, ["duplicate"])
        registry.sceneDisconnected("duplicate")
        XCTAssertEqual(registry.entries[.display(1)]?.sessionID, "replacement")
    }

    func testLateDismantleCannotUnregisterAReplacementOwner() {
        let registry = DeskWindowRegistry()
        let old = UUID(), replacement = UUID()
        registry.register(.display(1), owner: old, sessionID: "same-scene")
        registry.register(.display(1), owner: replacement, sessionID: "same-scene")
        registry.unregister(.display(1), owner: old)
        XCTAssertEqual(registry.entries[.display(1)]?.owner, replacement)
    }
    func testMissingNativeSessionCanBeOpenedAgain() {
        let registry = DeskWindowRegistry()
        registry.register(.display(1), owner: UUID(), sessionID: "stale")
        var created = 0
        registry.open(.display(1)) { created += 1 }
        XCTAssertFalse(registry.isOpen(1))
        XCTAssertNotNil(registry.message)
        registry.open(.display(1)) { created += 1 }
        XCTAssertEqual(created, 1)
    }

    func testLateActivationFailurePreservesReplacementRegistration() {
        let registry = DeskWindowRegistry()
        registry.register(.display(1), owner: UUID(), sessionID: "old")
        let captured = registry.entries
        registry.sceneDisconnected("old")
        let replacement = UUID()
        registry.register(.display(1), owner: replacement, sessionID: "new")
        registry.activationFailed(captured)
        XCTAssertEqual(registry.entries[.display(1)]?.owner, replacement)
        XCTAssertNil(registry.message)
    }

    func testSceneDisconnectReleasesOnlyItsWindows() {
        let registry = DeskWindowRegistry()
        registry.register(.display(1), owner: UUID(), sessionID: "one")
        registry.register(.display(2), owner: UUID(), sessionID: "two")
        registry.sceneDisconnected("one")
        XCTAssertFalse(registry.isOpen(1))
        XCTAssertTrue(registry.isOpen(2))
    }

    func testAnchorDetachReleasesRegistrationAndAllowsReopening() {
        let registry = DeskWindowRegistry()
        let anchor = DeskWindowAnchor.Anchor()
        anchor.registry = registry
        anchor.key = .display(1)
        anchor.reconcileBinding(sessionID: "one") {
            registry.register(.display(1), owner: anchor.owner, sessionID: "one")
        }
        anchor.reconcileBinding(sessionID: nil, attach: {})
        var created = false
        registry.open(.display(1)) { created = true }
        XCTAssertTrue(created)
        XCTAssertNil(anchor.boundKey)
    }

    func testAnchorReattachmentToSameSessionKeepsWindowAndMoveReplacesIt() {
        let registry = DeskWindowRegistry(activate: { _ in }, destroy: { _ in })
        let anchor = DeskWindowAnchor.Anchor()
        anchor.registry = registry
        anchor.key = .display(1)
        for session in ["one", "one", "two"] {
            anchor.reconcileBinding(sessionID: session) {
                registry.register(.display(1), owner: anchor.owner, sessionID: session)
            }
            XCTAssertEqual(registry.entries[.display(1)]?.sessionID, session)
        }
        XCTAssertEqual(registry.openDisplayCount, 1)
    }

    func testActivationFailureReleasesCapturedEntryForNextTap() {
        let registry = DeskWindowRegistry(activate: { _ in })
        registry.register(.display(1), owner: UUID(), sessionID: "one")
        registry.activationFailed(registry.entries)
        var created = false
        registry.open(.display(1)) { created = true }
        XCTAssertTrue(created)
    }

    func testDetachedOldAnchorCannotRemoveReplacementOwner() {
        let registry = DeskWindowRegistry()
        let anchor = DeskWindowAnchor.Anchor()
        anchor.registry = registry
        anchor.key = .display(1)
        anchor.reconcileBinding(sessionID: "one") {
            registry.register(.display(1), owner: anchor.owner, sessionID: "one")
        }
        let replacement = UUID()
        registry.register(.display(1), owner: replacement, sessionID: "one")
        anchor.reconcileBinding(sessionID: nil, attach: {})
        XCTAssertEqual(registry.entries[.display(1)]?.owner, replacement)
    }

    func testCloseAllIncludesLateNativeWindowsButNeverCancelsTheOverview() throws {
        var destroyed = [String]()
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        registry.open(.overview) {}
        registry.open(.display(1)) {}
        registry.open(.display(2)) {}
        XCTAssertTrue(registry.hasDisplayWindowsOrOpenings)
        let second = try XCTUnwrap(registry.openingToken(for: .display(2)))
        registry.closeAllDisplays()
        XCTAssertFalse(registry.hasDisplayWindowsOrOpenings)
        XCTAssertTrue(registry.register(.overview, owner: UUID(), sessionID: "desk"))
        let owner = UUID()
        for _ in 0..<3 {
            XCTAssertFalse(registry.register(.display(1), owner: owner, sessionID: "late"))
        }
        registry.creationFailed(.display(2), token: second)
        XCTAssertNil(registry.message, "A deliberate cancellation is not a window failure.")
        XCTAssertEqual(destroyed, ["late"])
        registry.sceneDisconnected("late")
        var created = false
        registry.open(.display(1)) { created = true }
        XCTAssertTrue(created, "Closing an in-flight screen cannot lock its button.")
    }

    func testTappingAnOpeningAfterCloseAllAcceptsOnlyTheNewToken() throws {
        var created = 0
        var closed: [String] = []
        let registry = DeskWindowRegistry(destroy: { closed.append($0) })
        registry.open(.display(3)) { created += 1 }
        let first = try XCTUnwrap(registry.openingToken(for: .display(3)))
        registry.closeAllDisplays()
        registry.open(.display(3)) { created += 1 }
        let second = try XCTUnwrap(registry.openingToken(for: .display(3)))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(registry.register(.display(3), owner: UUID(), sessionID: "old", openingToken: first))
        XCTAssertTrue(registry.register(.display(3), owner: UUID(), sessionID: "three", openingToken: second))
        XCTAssertEqual(created, 2)
        XCTAssertEqual(closed, ["old"])
    }

    func testTeardownPublishesAfterViewUpdateAndDoesNotResurrectAnchor() async throws {
        let registry = DeskWindowRegistry()
        let anchor = DeskWindowAnchor.Anchor()
        anchor.key = .display(3)
        anchor.registry = registry
        anchor.reconcileBinding(sessionID: "old") {
            registry.register(.display(3), owner: anchor.owner, sessionID: "old")
        }
        anchor.bindAfterViewUpdate()
        anchor.dismantleAfterViewUpdate()
        XCTAssertTrue(registry.isOpen(3), "Do not publish in dismantleUIView.")
        XCTAssertNil(anchor.boundRegistry)
        anchor.reconcileBinding(sessionID: "old") { XCTFail("Stale view reclaimed its session.") }
        try await Loopback.waitUntil { !registry.isOpen(3) }
    }

    func testDragAndCancelledTokenRetentionRemainsBoundedWhileRejectingRecentRetiredTokens() throws {
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) })
        let firstBatch = (0..<300).map { _ in registry.reserveDragOpening(.display(1)) }
        XCTAssertFalse(registry.register(.display(1), owner: UUID(), sessionID: "evicted", openingToken: firstBatch[0]))
        XCTAssertEqual(destroyed, ["evicted"])
        XCTAssertTrue(registry.register(.display(1), owner: UUID(), sessionID: "newest", openingToken: firstBatch[299]))

        let secondBatch = (0..<300).map { _ in registry.reserveDragOpening(.display(2)) }
        registry.closeAllDisplays()
        registry.sceneDisconnected("newest")

        // Heavy churn on a higher display ID must not evict lower displays' retired tokens either.
        let thirdBatch = (0..<300).map { _ in registry.reserveDragOpening(.display(3)) }
        registry.closeAllDisplays()

        _ = registry.reserveDragOpening(.display(1))
        _ = registry.reserveDragOpening(.display(2))
        _ = registry.reserveDragOpening(.display(3))
        XCTAssertFalse(registry.register(.display(1), owner: UUID(), sessionID: "d1-newest", openingToken: firstBatch[299]))
        XCTAssertFalse(registry.register(.display(1), owner: UUID(), sessionID: "d1-prev", openingToken: firstBatch[298]))
        XCTAssertFalse(registry.register(.display(2), owner: UUID(), sessionID: "d2-newest", openingToken: secondBatch[299]))
        XCTAssertFalse(registry.register(.display(2), owner: UUID(), sessionID: "d2-oldest-kept", openingToken: secondBatch[44]))
        XCTAssertFalse(registry.register(.display(3), owner: UUID(), sessionID: "d3-newest", openingToken: thirdBatch[299]))
        XCTAssertTrue(registry.register(.display(1), owner: UUID(), sessionID: "d1-evicted-oldest", openingToken: firstBatch[0]))

        registry.open(.display(2)) {}
        let fresh = try XCTUnwrap(registry.openingToken(for: .display(2)))
        XCTAssertTrue(registry.register(.display(2), owner: UUID(), sessionID: "fresh", openingToken: fresh))

        // Distinct retained keys are also bounded (64 keys FIFO/LRU).
        let bounded = DeskWindowRegistry()
        let many = (100..<170).map { UInt32($0) }.map { ($0, bounded.reserveDragOpening(.display($0))) }
        bounded.closeAllDisplays()
        _ = bounded.reserveDragOpening(.display(100))
        _ = bounded.reserveDragOpening(.display(106))
        _ = bounded.reserveDragOpening(.display(169))
        XCTAssertFalse(bounded.register(.display(169), owner: UUID(), sessionID: "k169", openingToken: many[69].1))
        XCTAssertFalse(bounded.register(.display(106), owner: UUID(), sessionID: "k106", openingToken: many[6].1))
        XCTAssertTrue(bounded.register(.display(100), owner: UUID(), sessionID: "k100", openingToken: many[0].1))
    }

    func testRecordWindowSizeValidatesBoundsAndDeduplicatesSmallChanges() {
        let registry = DeskWindowRegistry()
        var publications = 0
        let observation = registry.$windowSizes.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }

        let invalid = [
            CGSize.zero,
            CGSize(width: 99.9, height: 500),
            CGSize(width: 500, height: 99.9),
            CGSize(width: 4096.1, height: 500),
            CGSize(width: 500, height: 4096.1),
            CGSize(width: -200, height: 500),
            CGSize(width: CGFloat.nan, height: 500),
            CGSize(width: 500, height: CGFloat.infinity),
            CGSize(width: -CGFloat.infinity, height: 500),
        ]
        for size in invalid {
            registry.recordWindowSize(size, for: 1)
        }
        registry.recordWindowSize(CGSize(width: 800, height: 600), for: 0)
        XCTAssertTrue(registry.windowSizes.isEmpty)
        XCTAssertEqual(publications, 0)

        registry.recordWindowSize(CGSize(width: 100, height: 100), for: 2)
        registry.recordWindowSize(CGSize(width: 4096, height: 4096), for: 3)
        XCTAssertEqual(registry.windowSizes[2], CGSize(width: 100, height: 100))
        XCTAssertEqual(registry.windowSizes[3], CGSize(width: 4096, height: 4096))
        XCTAssertEqual(publications, 2)

        registry.recordWindowSize(CGSize(width: 1000, height: 600), for: 1)
        XCTAssertEqual(publications, 3)

        registry.recordWindowSize(CGSize(width: 1000.5, height: 600.5), for: 1)
        registry.recordWindowSize(CGSize(width: 1001, height: 601), for: 1)
        registry.recordWindowSize(CGSize(width: 999, height: 599), for: 1)
        XCTAssertEqual(registry.windowSizes[1], CGSize(width: 1000, height: 600))
        XCTAssertEqual(publications, 3)

        registry.recordWindowSize(CGSize(width: 1001.5, height: 600), for: 1)
        XCTAssertEqual(registry.windowSizes[1], CGSize(width: 1001.5, height: 600))
        XCTAssertEqual(publications, 4)

        registry.recordWindowSize(CGSize(width: 1001.5, height: 601.1), for: 1)
        XCTAssertEqual(registry.windowSizes[1], CGSize(width: 1001.5, height: 601.1))
        XCTAssertEqual(publications, 5)
    }

    func testEnqueuePlacementsDequeuesInFIFOOrderAndConsumesPlannedOptionsOnce() {
        let registry = DeskWindowRegistry()
        XCTAssertNil(registry.nextPlannedPlacement())
        XCTAssertNil(registry.lastPlannedSlot)

        let first = DeskWindowRegistry.PendingPlacement(slot: .leading, size: CGSize(width: 900, height: 600))
        let second = DeskWindowRegistry.PendingPlacement(slot: .trailing, size: nil)
        let third = DeskWindowRegistry.PendingPlacement(slot: .utilityPanel, size: CGSize(width: 600, height: 400))
        let options1 = SavedWorkspace.ScreenOptions(interactionMode: "pointer", focusView: true)
        let options3 = SavedWorkspace.ScreenOptions(compactChrome: true, dimSurroundings: true)

        registry.enqueuePlacements([(1, first, options1), (2, second, nil)])
        registry.enqueuePlacements([(3, third, options3)])

        XCTAssertEqual(registry.nextPlannedPlacement(), first)
        XCTAssertEqual(registry.lastPlannedSlot, .leading)
        XCTAssertEqual(registry.nextPlannedPlacement(), second)
        XCTAssertEqual(registry.lastPlannedSlot, .trailing)
        XCTAssertEqual(registry.nextPlannedPlacement(), third)
        XCTAssertEqual(registry.lastPlannedSlot, .utilityPanel)
        XCTAssertNil(registry.nextPlannedPlacement())
        XCTAssertNil(registry.lastPlannedSlot)

        XCTAssertEqual(registry.consumePlannedOptions(for: 1), options1)
        XCTAssertNil(registry.consumePlannedOptions(for: 1))
        XCTAssertNil(registry.consumePlannedOptions(for: 2))
        XCTAssertEqual(registry.consumePlannedOptions(for: 3), options3)
        XCTAssertNil(registry.consumePlannedOptions(for: 3))
    }

    func testRequestWindowSizeUpdatesTokenOnEveryValidRequest() throws {
        let registry = DeskWindowRegistry()
        registry.requestWindowSize(CGSize(width: 50, height: 50), for: 1)
        registry.requestWindowSize(CGSize(width: 5000, height: 500), for: 1)
        registry.requestWindowSize(CGSize(width: CGFloat.nan, height: 600), for: 1)
        registry.requestWindowSize(CGSize(width: 1200, height: 700), for: 0)
        XCTAssertTrue(registry.resizeRequests.isEmpty)

        registry.requestWindowSize(CGSize(width: 1280, height: 720), for: 1)
        let first = try XCTUnwrap(registry.resizeRequests[1])
        XCTAssertEqual(first.size, CGSize(width: 1280, height: 720))

        registry.requestWindowSize(CGSize(width: 1280, height: 720), for: 1)
        let second = try XCTUnwrap(registry.resizeRequests[1])
        XCTAssertEqual(second.size, CGSize(width: 1280, height: 720))
        XCTAssertNotEqual(first.token, second.token)

        registry.requestWindowSize(CGSize(width: 1600, height: 900), for: 1)
        let third = try XCTUnwrap(registry.resizeRequests[1])
        XCTAssertEqual(third.size, CGSize(width: 1600, height: 900))
        XCTAssertNotEqual(second.token, third.token)
    }

    func testOpenDisplayIDsInOrderTracksRegisterAndUnregister() {
        let registry = DeskWindowRegistry()
        let owner1 = UUID(), replacement1 = UUID(), owner2 = UUID(), owner3 = UUID()
        registry.register(.overview, owner: UUID(), sessionID: "desk")
        registry.register(.display(3), owner: owner3, sessionID: "three")
        registry.register(.display(1), owner: owner1, sessionID: "one")
        registry.register(.display(2), owner: owner2, sessionID: "two")
        XCTAssertEqual(registry.openDisplayIDsInOrder(), [3, 1, 2])

        registry.register(.display(1), owner: replacement1, sessionID: "one")
        registry.unregister(.display(1), owner: owner1)
        XCTAssertEqual(registry.openDisplayIDsInOrder(), [3, 1, 2])

        registry.unregister(.display(1), owner: replacement1)
        XCTAssertEqual(registry.openDisplayIDsInOrder(), [3, 2])

        registry.sceneDisconnected("three")
        XCTAssertEqual(registry.openDisplayIDsInOrder(), [2])

        registry.register(.display(1), owner: UUID(), sessionID: "one-again")
        XCTAssertEqual(registry.openDisplayIDsInOrder(), [2, 1])
    }

    func testRestoreWorkspaceClosesUnreferencedDisplaysPreservingOverview() throws {
        let suite = "VisionDeskRegistryRestoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SavedScreenSetStore(defaults: defaults)
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) }, savedScreens: store)
        let route = MacRoute.service(name: "Synthetic Mac", type: "_visiondesk._tcp", domain: "local.")
        let displays = [
            DisplayInfo(id: 1, name: "Main", width: 1920, height: 1080, originX: 0, originY: 0, pointWidth: 960, pointHeight: 540),
            DisplayInfo(id: 2, name: "Side", width: 1920, height: 1080, originX: 960, originY: 0, pointWidth: 960, pointHeight: 540),
            DisplayInfo(id: 3, name: "Third", width: 1920, height: 1080, originX: 1920, originY: 0, pointWidth: 960, pointHeight: 540),
        ]
        let options1 = SavedWorkspace.ScreenOptions(focusView: true)
        let options3 = SavedWorkspace.ScreenOptions(compactChrome: true)
        let size1 = CGSize(width: 1000, height: 562)
        let size3 = CGSize(width: 1200, height: 675)

        let workspace = try XCTUnwrap(store.saveWorkspace(
            name: "Coding",
            route: route,
            displays: displays,
            openOrder: [1, 3],
            arrangement: .row,
            windowSizes: [1: size1, 3: size3],
            screenOptions: [1: options1, 3: options3],
            closeOthers: true
        ))
        let expected = store.resolve(workspace, displays: displays)
        let expectedThree = try XCTUnwrap(expected.first(where: { $0.displayID == 3 }))

        registry.register(.overview, owner: UUID(), sessionID: "desk")
        registry.register(.display(1), owner: UUID(), sessionID: "one")
        registry.register(.display(2), owner: UUID(), sessionID: "two")

        var opened: [UInt32] = []
        registry.restoreWorkspace(workspace, displays: displays) { opened = $0 }

        XCTAssertEqual(destroyed, ["two"])
        XCTAssertNotNil(registry.entries[.overview])
        XCTAssertEqual(opened, expected.map(\.displayID))
        XCTAssertEqual(Set(opened), [1, 3])
        XCTAssertEqual(registry.resizeRequests[1]?.size, size1)
        XCTAssertNil(registry.resizeRequests[3])
        XCTAssertEqual(registry.consumePlannedOptions(for: 1), options1)
        XCTAssertNil(registry.consumePlannedOptions(for: 1))
        XCTAssertEqual(registry.consumePlannedOptions(for: 3), options3)
        XCTAssertEqual(registry.nextPlannedPlacement(),
                       DeskWindowRegistry.PendingPlacement(slot: expectedThree.slot, size: size3))
        XCTAssertNil(registry.nextPlannedPlacement())
    }

    func testRestoreWorkspaceKeepsOtherDisplaysWhenCloseOthersIsFalse() throws {
        let suite = "VisionDeskRegistryRestoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SavedScreenSetStore(defaults: defaults)
        var destroyed: [String] = []
        let registry = DeskWindowRegistry(destroy: { destroyed.append($0) }, savedScreens: store)
        let route = MacRoute.service(name: "Synthetic Mac", type: "_visiondesk._tcp", domain: "local.")
        let displays = [
            DisplayInfo(id: 1, name: "Main", width: 1920, height: 1080, originX: 0, originY: 0, pointWidth: 960, pointHeight: 540),
            DisplayInfo(id: 2, name: "Side", width: 1920, height: 1080, originX: 960, originY: 0, pointWidth: 960, pointHeight: 540),
        ]
        let workspace = try XCTUnwrap(store.saveWorkspace(
            name: "Main Only",
            route: route,
            displays: displays,
            openOrder: [1],
            closeOthers: false
        ))

        registry.register(.overview, owner: UUID(), sessionID: "desk")
        registry.register(.display(1), owner: UUID(), sessionID: "one")
        registry.register(.display(2), owner: UUID(), sessionID: "two")

        var opened: [UInt32] = []
        registry.restoreWorkspace(workspace, displays: displays) { opened = $0 }

        XCTAssertTrue(destroyed.isEmpty)
        XCTAssertEqual(opened, [1])
        XCTAssertNil(registry.nextPlannedPlacement())
    }
}
