import CoreGraphics
import DeskCore
import Foundation
import XCTest
@testable import VisionDesk

@MainActor
final class SavedScreenSetTests: XCTestCase {
    private let route = MacRoute.service(name: "Synthetic Mac", type: "_visiondesk._tcp", domain: "local.")

    private func display(_ id: UInt32, name: String? = nil, width: Int = 1920) -> DisplayInfo {
        DisplayInfo(id: id, name: name ?? "Screen \(id)", width: width, height: 1080,
                    originX: 900, originY: -300, pointWidth: 960, pointHeight: 540)
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "VisionDeskSavedScreenTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    func testFreshStoreRestoresOnlyExplicitOpenSelectionWithoutCoordinates() throws {
        try withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(store.save(route: route, displays: [display(2), display(1), display(3)], openIDs: [1, 3, 99]))
            let fresh = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(fresh.hasSaved(route: route))
            XCTAssertEqual(fresh.restoredIDs(route: route, displays: [display(3), display(1), display(2)]), [1, 3])
            let data = try XCTUnwrap(defaults.data(forKey: SavedScreenSetStore.preferenceKey))
            let json = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(json.contains("originX"))
            XCTAssertFalse(json.contains("originY"))
            XCTAssertFalse(json.contains("pairing"))
        }
    }

    func testExactRouteIsolationAndLastSetReplacement() {
        withDefaults { defaults in
            let other = MacRoute.service(name: "Another Mac", type: "_visiondesk._tcp", domain: "local.")
            let store = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(store.save(route: route, displays: [display(1)], openIDs: [1]))
            XCTAssertFalse(store.hasSaved(route: other))
            XCTAssertEqual(store.restoredIDs(route: other, displays: [display(1)]), [])
            XCTAssertTrue(store.save(route: other, displays: [display(2)], openIDs: [2]))
            XCTAssertFalse(store.hasSaved(route: route))
            XCTAssertEqual(SavedScreenSetStore(defaults: defaults).restoredIDs(route: other, displays: [display(2)]), [2])
        }
    }

    func testChangedIDsRequireUniqueMatchingNameAndGeometry() {
        withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(store.save(route: route, displays: [display(1, name: "Portrait"), display(2, name: "Main")], openIDs: [1, 2]))
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(20, name: "Main"), display(10, name: "Portrait")]), [10, 20])
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(1, name: "Replacement"), display(2, name: "Main")]), [2])
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(1, name: "Portrait", width: 2560)]), [])
        }
    }

    func testAmbiguousFallbackNeverChoosesAnArbitraryDisplay() {
        withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(store.save(route: route, displays: [display(1, name: "Identical"), display(2, name: "Identical")], openIDs: [1, 2]))
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(10, name: "Identical")]), [])
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(2, name: "Identical"), display(1, name: "Identical")]), [1, 2])
            XCTAssertTrue(store.save(route: route, displays: [display(1, name: "Main")], openIDs: [1]))
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(10, name: "Main"), display(20, name: "Main")]), [])
            XCTAssertEqual(store.restoredIDs(route: route, displays: []), [])
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(1, name: "Main"), display(1, name: "Main")]), [])
        }
    }

    func testEmptyInvalidOrOversizedSavePreservesPreviousSelection() throws {
        try withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(store.save(route: route, displays: [display(1)], openIDs: [1]))
            let original = try XCTUnwrap(defaults.data(forKey: SavedScreenSetStore.preferenceKey))
            XCTAssertFalse(store.save(route: route, displays: [display(2)], openIDs: []))
            XCTAssertFalse(store.save(route: .address("invalid"), displays: [display(2)], openIDs: [2]))
            XCTAssertFalse(store.save(route: route, displays: [display(0)], openIDs: [0]))
            XCTAssertFalse(store.save(route: route, displays: [display(1), display(1)], openIDs: [1]))
            XCTAssertFalse(store.save(route: route, displays: (1...5).map { display(UInt32($0)) }, openIDs: [1, 2, 3, 4, 5]))
            XCTAssertEqual(defaults.data(forKey: SavedScreenSetStore.preferenceKey), original)
            XCTAssertEqual(store.restoredIDs(route: route, displays: [display(1)]), [1])
        }
    }

    func testMalformedOversizedAndInvalidStoredRecordsFailClosed() throws {
        try withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(store.save(route: route, displays: [display(1)], openIDs: [1]))
            let data = try XCTUnwrap(defaults.data(forKey: SavedScreenSetStore.preferenceKey))
            let base = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var cases = [Data("not JSON".utf8), Data(repeating: 32, count: SavedScreenSetStore.maximumBytes + 1)]
            var record = base
            record["version"] = 99
            cases.append(try JSONSerialization.data(withJSONObject: record))
            let screens = try XCTUnwrap(base["screens"] as? [[String: Any]])
            record = base; record["screens"] = Array(repeating: screens[0], count: 5)
            cases.append(try JSONSerialization.data(withJSONObject: record))
            record = base; record["screens"] = [screens[0], screens[0]]
            cases.append(try JSONSerialization.data(withJSONObject: record))
            var invalid = screens[0]; invalid["width"] = 0
            record = base; record["screens"] = [invalid]
            cases.append(try JSONSerialization.data(withJSONObject: record))
            record = base; record["route"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MacRoute.address("invalid")))
            cases.append(try JSONSerialization.data(withJSONObject: record))
            for bytes in cases {
                defaults.set(bytes, forKey: SavedScreenSetStore.preferenceKey)
                let fresh = SavedScreenSetStore(defaults: defaults)
                XCTAssertFalse(fresh.hasSaved(route: route))
                XCTAssertEqual(fresh.restoredIDs(route: route, displays: [display(1)]), [])
            }
        }
    }

    // MARK: - v2 Named Workspaces

    private func locatedDisplay(
        _ id: UInt32,
        name: String? = nil,
        originX: Double = 0,
        originY: Double = 0,
        width: Int = 1920,
        height: Int = 1080
    ) -> DisplayInfo {
        DisplayInfo(id: id, name: name ?? "Screen \(id)", width: width, height: height,
                    originX: originX, originY: originY, pointWidth: 960, pointHeight: 540)
    }

    func testArrangementMetadataAndAvailableSymbols() {
        XCTAssertEqual(
            SavedWorkspace.Arrangement.allCases,
            [.matchMac, .row, .aroundOverview, .stacked, .focusSingle]
        )
        for arrangement in SavedWorkspace.Arrangement.allCases {
            XCTAssertEqual(arrangement.id, arrangement.rawValue)
            XCTAssertFalse(arrangement.title.isEmpty)
            XCTAssertFalse(arrangement.symbol.isEmpty)
        }
        XCTAssertTrue(SavedWorkspace.availableSymbols.contains("rectangle.3.group"))
    }

    func testMultipleNamedWorkspacesPerRouteUpdateAndLimit() throws {
        try withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            let d1 = locatedDisplay(1, originX: 0)
            let d2 = locatedDisplay(2, originX: 1920)
            let d3 = locatedDisplay(3, originX: 3840)

            let first = try XCTUnwrap(store.saveWorkspace(
                name: "  Coding  ",
                symbol: "terminal",
                route: route,
                displays: [d1, d2, d3],
                openOrder: [2, 1, 2, 99],
                arrangement: .aroundOverview,
                closeOthers: false,
                setAsDefault: true
            ))
            XCTAssertEqual(first.name, "Coding")
            XCTAssertEqual(first.symbol, "terminal")
            XCTAssertEqual(first.screens.map(\.id), [2, 1])
            XCTAssertFalse(first.closeOthers)
            XCTAssertTrue(first.isDefault)

            let second = try XCTUnwrap(store.saveWorkspace(
                name: "Writing",
                symbol: "   ",
                route: route,
                displays: [d1, d2],
                openOrder: [1],
                arrangement: .focusSingle
            ))
            XCTAssertEqual(second.symbol, "rectangle.3.group")
            XCTAssertTrue(second.closeOthers)
            XCTAssertFalse(second.isDefault)

            let fresh = SavedScreenSetStore(defaults: defaults)
            let listed = fresh.workspaces(for: route)
            XCTAssertEqual(listed.count, 2)
            XCTAssertEqual(listed.first?.id, first.id)
            XCTAssertEqual(Set(listed.map(\.name)), ["Coding", "Writing"])

            // Update existing workspace in place without increasing count.
            let updated = try XCTUnwrap(fresh.saveWorkspace(
                id: first.id,
                name: "Deep Coding",
                symbol: "display.2",
                route: route,
                displays: [d1, d2, d3],
                openOrder: [1, 2, 3],
                arrangement: .matchMac,
                setAsDefault: true
            ))
            XCTAssertEqual(updated.id, first.id)
            XCTAssertEqual(fresh.workspaces(for: route).count, 2)
            XCTAssertEqual(fresh.defaultWorkspace(for: route)?.name, "Deep Coding")
            XCTAssertEqual(fresh.defaultWorkspace(for: route)?.screens.map(\.id), [1, 2, 3])

            // Enforce maximumWorkspacesPerRoute (12) per route, independent across routes.
            for index in 3...SavedScreenSetStore.maximumWorkspacesPerRoute {
                XCTAssertNotNil(fresh.saveWorkspace(
                    name: "Space \(index)", route: route, displays: [d1], openOrder: [1]
                ))
            }
            XCTAssertEqual(fresh.workspaces(for: route).count, SavedScreenSetStore.maximumWorkspacesPerRoute)
            let snapshot = try XCTUnwrap(defaults.data(forKey: SavedScreenSetStore.workspacesPreferenceKey))
            XCTAssertNil(fresh.saveWorkspace(name: "Overflow", route: route, displays: [d1], openOrder: [1]))
            XCTAssertEqual(defaults.data(forKey: SavedScreenSetStore.workspacesPreferenceKey), snapshot)

            let other = MacRoute.address("127.0.0.1:4242")
            XCTAssertNil(fresh.duplicateWorkspace(id: first.id))
            XCTAssertNotNil(fresh.saveWorkspace(name: "Other Mac", route: other, displays: [d1], openOrder: [1]))
        }
    }

    func testRenameDuplicateDeleteDefaultToggleAndAutoRestore() throws {
        try withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            XCTAssertFalse(store.autoRestoreDefault)
            store.autoRestoreDefault = true
            XCTAssertTrue(SavedScreenSetStore(defaults: defaults).autoRestoreDefault)
            store.autoRestoreDefault = false
            XCTAssertFalse(SavedScreenSetStore(defaults: defaults).autoRestoreDefault)
            defaults.set("true", forKey: SavedScreenSetStore.autoRestorePreferenceKey)
            XCTAssertFalse(SavedScreenSetStore(defaults: defaults).autoRestoreDefault)

            let d1 = locatedDisplay(1, originX: 0)
            let d2 = locatedDisplay(2, originX: 1920)
            let options = SavedWorkspace.ScreenOptions(
                interactionMode: "pointer", focusView: true, compactChrome: true, dimSurroundings: false
            )
            let original = try XCTUnwrap(store.saveWorkspace(
                name: "Studio",
                symbol: "desktopcomputer",
                route: route,
                displays: [d1, d2],
                openOrder: [1, 2],
                arrangement: .stacked,
                windowSizes: [1: CGSize(width: 1200, height: 700)],
                screenOptions: [1: options],
                closeOthers: false,
                setAsDefault: true
            ))

            // Rename validation and persistence.
            XCTAssertFalse(store.renameWorkspace(id: original.id, name: "   "))
            XCTAssertFalse(store.renameWorkspace(id: original.id, name: "Line\nBreak"))
            XCTAssertFalse(store.renameWorkspace(id: original.id, name: String(repeating: "a", count: 129)))
            XCTAssertFalse(store.renameWorkspace(id: UUID(), name: "Missing"))
            XCTAssertTrue(store.renameWorkspace(id: original.id, name: "  Studio Main  "))
            XCTAssertEqual(SavedScreenSetStore(defaults: defaults).defaultWorkspace(for: route)?.name, "Studio Main")

            // Duplicate copies contents, gets unique ID/name, and is never default.
            let copy1 = try XCTUnwrap(store.duplicateWorkspace(id: original.id))
            XCTAssertNotEqual(copy1.id, original.id)
            XCTAssertEqual(copy1.name, "Studio Main Copy")
            XCTAssertEqual(copy1.symbol, "desktopcomputer")
            XCTAssertEqual(copy1.arrangement, .stacked)
            XCTAssertEqual(copy1.screens, store.defaultWorkspace(for: route)?.screens)
            XCTAssertFalse(copy1.closeOthers)
            XCTAssertFalse(copy1.isDefault)

            let copy2 = try XCTUnwrap(store.duplicateWorkspace(id: original.id))
            XCTAssertEqual(copy2.name, "Studio Main Copy 2")
            XCTAssertFalse(copy2.isDefault)
            XCTAssertNil(store.duplicateWorkspace(id: UUID()))

            // Duplicating a max-length name stays within the byte bound.
            let longName = String(repeating: "x", count: 128)
            let longWS = try XCTUnwrap(store.saveWorkspace(name: longName, route: route, displays: [d1], openOrder: [1]))
            let longCopy = try XCTUnwrap(store.duplicateWorkspace(id: longWS.id))
            XCTAssertLessThanOrEqual(longCopy.name.utf8.count, 128)
            XCTAssertTrue(longCopy.name.hasSuffix(" Copy"))

            // Default toggle switches default, ignores mismatched/unknown IDs, and clears on nil.
            let otherRoute = MacRoute.service(name: "Other Mac", type: "_visiondesk._tcp", domain: "local.")
            let otherWS = try XCTUnwrap(store.saveWorkspace(
                name: "Other Default", route: otherRoute, displays: [d1], openOrder: [1], setAsDefault: true
            ))
            store.setDefaultWorkspace(id: UUID(), route: route)
            store.setDefaultWorkspace(id: otherWS.id, route: route)
            XCTAssertEqual(store.defaultWorkspace(for: route)?.id, original.id)

            store.setDefaultWorkspace(id: copy1.id, route: route)
            XCTAssertEqual(store.defaultWorkspace(for: route)?.id, copy1.id)
            XCTAssertEqual(store.workspaces(for: route).filter(\.isDefault).count, 1)
            XCTAssertEqual(store.defaultWorkspace(for: otherRoute)?.id, otherWS.id)

            store.setDefaultWorkspace(id: nil, route: route)
            XCTAssertNil(store.defaultWorkspace(for: route))
            XCTAssertEqual(store.defaultWorkspace(for: otherRoute)?.id, otherWS.id)

            // Deleting default leaves no default without promoting siblings.
            store.setDefaultWorkspace(id: copy1.id, route: route)
            store.deleteWorkspace(id: UUID())
            store.deleteWorkspace(id: copy1.id)
            let reloaded = SavedScreenSetStore(defaults: defaults)
            XCTAssertNil(reloaded.workspaces.first { $0.id == copy1.id })
            XCTAssertNil(reloaded.defaultWorkspace(for: route))
        }
    }

    func testWorkspaceRouteIsolation() throws {
        try withDefaults { defaults in
            let other = MacRoute.service(name: "MacBook Pro", type: "_visiondesk._tcp", domain: "local.")
            let remote = MacRoute.address("100.64.0.10:58271")
            let invalid = MacRoute.address("not valid")
            let store = SavedScreenSetStore(defaults: defaults)
            let d1 = locatedDisplay(1)

            let w1 = try XCTUnwrap(store.saveWorkspace(name: "A", route: route, displays: [d1], openOrder: [1], setAsDefault: true))
            let w2 = try XCTUnwrap(store.saveWorkspace(name: "B", route: other, displays: [d1], openOrder: [1], setAsDefault: true))
            let w3 = try XCTUnwrap(store.saveWorkspace(name: "C", route: remote, displays: [d1], openOrder: [1]))
            XCTAssertNil(store.saveWorkspace(name: "Bad", route: invalid, displays: [d1], openOrder: [1]))

            let fresh = SavedScreenSetStore(defaults: defaults)
            XCTAssertEqual(fresh.workspaces(for: route).map(\.id), [w1.id])
            XCTAssertEqual(fresh.workspaces(for: other).map(\.id), [w2.id])
            XCTAssertEqual(fresh.workspaces(for: remote).map(\.id), [w3.id])
            XCTAssertEqual(fresh.workspaces(for: invalid), [])
            XCTAssertNil(fresh.defaultWorkspace(for: invalid))
            XCTAssertEqual(fresh.defaultWorkspace(for: route)?.id, w1.id)
            XCTAssertEqual(fresh.defaultWorkspace(for: other)?.id, w2.id)
            XCTAssertNil(fresh.defaultWorkspace(for: remote))
        }
    }

    func testV1MigrationPopulatesDefaultWithoutDeletingV1() throws {
        try withDefaults { defaults in
            let legacy = SavedScreenSetStore(defaults: defaults)
            let d1 = locatedDisplay(1, name: "Left", originX: 0)
            let d2 = locatedDisplay(2, name: "Right", originX: 1920)
            XCTAssertTrue(legacy.save(route: route, displays: [d2, d1], openIDs: [1, 2]))
            let v1Bytes = try XCTUnwrap(defaults.data(forKey: SavedScreenSetStore.preferenceKey))
            XCTAssertNil(defaults.object(forKey: SavedScreenSetStore.workspacesPreferenceKey))

            let migrated = SavedScreenSetStore(defaults: defaults)
            XCTAssertEqual(defaults.data(forKey: SavedScreenSetStore.preferenceKey), v1Bytes)
            XCTAssertTrue(migrated.hasSaved(route: route))
            XCTAssertEqual(migrated.restoredIDs(route: route, displays: [d1, d2]), [1, 2])
            XCTAssertEqual(migrated.workspaces.count, 1)

            let workspace = try XCTUnwrap(migrated.defaultWorkspace(for: route))
            XCTAssertEqual(workspace.name, "Saved Screens")
            XCTAssertEqual(workspace.arrangement, .matchMac)
            XCTAssertTrue(workspace.isDefault)
            XCTAssertEqual(workspace.route, route)
            XCTAssertEqual(workspace.screens.map(\.id), [1, 2])
            XCTAssertTrue(workspace.screens.allSatisfy { $0.slot == nil && $0.windowWidth == nil && $0.windowHeight == nil })

            let resolved = migrated.resolve(workspace, displays: [d2, d1])
            XCTAssertEqual(resolved.map(\.displayID), [1, 2])
            XCTAssertEqual(resolved.map(\.slot), [.leading, .trailing])

            // Deleting the migrated workspace persists empty v2 so v1 is not resurrected, yet v1 stays intact.
            migrated.deleteWorkspace(id: workspace.id)
            let afterDelete = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(afterDelete.workspaces.isEmpty)
            XCTAssertEqual(defaults.data(forKey: SavedScreenSetStore.preferenceKey), v1Bytes)

            // Corrupt v2 key with valid v1 still fails closed instead of re-migrating v1.
            defaults.set(Data("corrupt".utf8), forKey: SavedScreenSetStore.workspacesPreferenceKey)
            let corruptV2 = SavedScreenSetStore(defaults: defaults)
            XCTAssertTrue(corruptV2.workspaces.isEmpty)
            XCTAssertTrue(corruptV2.hasSaved(route: route))

            // Corrupt v1 with absent v2 yields empty workspaces.
            defaults.removeObject(forKey: SavedScreenSetStore.workspacesPreferenceKey)
            defaults.set(Data("corrupt".utf8), forKey: SavedScreenSetStore.preferenceKey)
            XCTAssertTrue(SavedScreenSetStore(defaults: defaults).workspaces.isEmpty)
        }
    }

    func testOrderedAndSlottedArrangements() {
        let d1 = locatedDisplay(1, originX: 0, originY: 0)
        let d2 = locatedDisplay(2, originX: 1920, originY: 0)
        let d3 = locatedDisplay(3, originX: 3840, originY: 0)
        let d4 = locatedDisplay(4, originX: 5760, originY: 0)
        let invalid = locatedDisplay(0, originX: -100, originY: 0)

        XCTAssertTrue(SavedScreenSetStore.orderedAndSlotted(displays: [], arrangement: .matchMac).isEmpty)
        XCTAssertTrue(SavedScreenSetStore.orderedAndSlotted(displays: [invalid], arrangement: .matchMac).isEmpty)

        // matchMac: 1 display
        let one = SavedScreenSetStore.orderedAndSlotted(displays: [d2, d2, invalid], arrangement: .matchMac)
        XCTAssertEqual(one.map(\.0), [2])
        XCTAssertEqual(one.map(\.1), [.trailing])

        // matchMac: 2 horizontal
        let twoH = SavedScreenSetStore.orderedAndSlotted(displays: [d2, d1], arrangement: .matchMac)
        XCTAssertEqual(twoH.map(\.0), [1, 2])
        XCTAssertEqual(twoH.map(\.1), [.leading, .trailing])

        // matchMac: 2 stacked (abs(dy) > abs(dx))
        let top = locatedDisplay(10, originX: 100, originY: 0)
        let bottom = locatedDisplay(11, originX: 200, originY: 1080)
        let twoV = SavedScreenSetStore.orderedAndSlotted(displays: [bottom, top], arrangement: .matchMac)
        XCTAssertEqual(twoV.map(\.0), [10, 11])
        XCTAssertEqual(twoV.map(\.1), [.above, .below])

        // matchMac: 3 displays
        let three = SavedScreenSetStore.orderedAndSlotted(displays: [d3, d1, d2], arrangement: .matchMac)
        XCTAssertEqual(three.map(\.0), [1, 2, 3])
        XCTAssertEqual(three.map(\.1), [.leading, .above, .trailing])

        // matchMac: 4 displays with originX/originY tie-breakers
        let tieA = locatedDisplay(5, originX: 0, originY: 0)
        let tieB = locatedDisplay(2, originX: 0, originY: 0)
        let tieC = locatedDisplay(1, originX: 0, originY: 500)
        let right = locatedDisplay(3, originX: 1920, originY: -100)
        let four = SavedScreenSetStore.orderedAndSlotted(displays: [right, tieC, tieA, tieB], arrangement: .matchMac)
        XCTAssertEqual(four.map(\.0), [2, 5, 1, 3])
        XCTAssertEqual(four.map(\.1), [.leading, .trailing, .above, .below])

        // row: sorted by originX, id -> all .trailing
        let row = SavedScreenSetStore.orderedAndSlotted(displays: [d3, tieA, tieB], arrangement: .row)
        XCTAssertEqual(row.map(\.0), [2, 5, 3])
        XCTAssertEqual(row.map(\.1), [.trailing, .trailing, .trailing])

        let rowDistinct = SavedScreenSetStore.orderedAndSlotted(displays: [d3, d1, d4, d2], arrangement: .row)
        XCTAssertEqual(rowDistinct.map(\.0), [1, 2, 3, 4])
        XCTAssertEqual(rowDistinct.map(\.1), [.trailing, .trailing, .trailing, .trailing])

        // aroundOverview: preserves input order, cycles [.trailing, .leading, .above, .below]
        let around = SavedScreenSetStore.orderedAndSlotted(displays: [d3, d1, d4, d2], arrangement: .aroundOverview)
        XCTAssertEqual(around.map(\.0), [3, 1, 4, 2])
        XCTAssertEqual(around.map(\.1), [.trailing, .leading, .above, .below])

        // stacked: preserves input order, cycles [.above, .below, .above, .below]
        let stacked = SavedScreenSetStore.orderedAndSlotted(displays: [d4, d2, d1, d3], arrangement: .stacked)
        XCTAssertEqual(stacked.map(\.0), [4, 2, 1, 3])
        XCTAssertEqual(stacked.map(\.1), [.above, .below, .above, .below])

        // focusSingle: keeps first display only with .trailing
        let focus = SavedScreenSetStore.orderedAndSlotted(displays: [d3, d1, d2], arrangement: .focusSingle)
        XCTAssertEqual(focus.map(\.0), [3])
        XCTAssertEqual(focus.map(\.1), [.trailing])
    }

    func testWindowSizeOptionsRoundTripResolveAndNoOriginCoordinatesInJSON() throws {
        try withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            let d1 = locatedDisplay(1, name: "Main", originX: 0, originY: -400)
            let d2 = locatedDisplay(2, name: "Side", originX: 1920, originY: 120)
            let d3 = locatedDisplay(3, name: "Portrait", originX: -1080, originY: 0, width: 1080, height: 1920)
            let d4 = locatedDisplay(4, name: "Aux", originX: 3840, originY: 0)
            let opts1 = SavedWorkspace.ScreenOptions(
                interactionMode: "interact", focusView: true, compactChrome: true, dimSurroundings: true
            )
            let opts2 = SavedWorkspace.ScreenOptions(
                interactionMode: "bad mode", focusView: false, compactChrome: true, dimSurroundings: false
            )

            let saved = try XCTUnwrap(store.saveWorkspace(
                name: "Full Desk",
                route: route,
                displays: [d1, d2, d3, d4],
                openOrder: [1, 2, 3, 4],
                arrangement: .matchMac,
                windowSizes: [
                    1: CGSize(width: 100, height: 4096),
                    2: CGSize(width: 99, height: 500),
                    3: CGSize(width: CGFloat.nan, height: 600),
                    4: CGSize(width: 1200, height: 4097)
                ],
                screenOptions: [1: opts1, 2: opts2]
            ))

            let data = try XCTUnwrap(defaults.data(forKey: SavedScreenSetStore.workspacesPreferenceKey))
            let json = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(json.contains("originX"))
            XCTAssertFalse(json.contains("originY"))
            XCTAssertFalse(json.contains("pairing"))

            let fresh = SavedScreenSetStore(defaults: defaults)
            let reloaded = try XCTUnwrap(fresh.workspaces(for: route).first { $0.id == saved.id })
            XCTAssertEqual(reloaded, saved)

            // Resolve with changed IDs matching unique signatures.
            let live1 = locatedDisplay(10, name: "Main", originX: 0, originY: 0)
            let live2 = locatedDisplay(20, name: "Side", originX: 1920, originY: 0)
            let live3 = locatedDisplay(30, name: "Portrait", originX: -1080, originY: 0, width: 1080, height: 1920)
            let live4 = locatedDisplay(40, name: "Aux", originX: 3840, originY: 0)
            let resolved = fresh.resolve(reloaded, displays: [live4, live2, live1, live3])
            let byID = Dictionary(uniqueKeysWithValues: resolved.map { ($0.displayID, $0) })
            XCTAssertEqual(byID[10]?.windowSize, CGSize(width: 100, height: 4096))
            XCTAssertEqual(byID[10]?.options, opts1)
            XCTAssertNil(byID[20]?.windowSize)
            XCTAssertEqual(byID[20]?.options, SavedWorkspace.ScreenOptions(interactionMode: nil, compactChrome: true))
            XCTAssertNil(byID[30]?.windowSize)
            XCTAssertNil(byID[40]?.windowSize)

            // Explicit slot override is preserved; invalid in-memory window size resolves to nil.
            var overridden = reloaded
            overridden.screens[0].slot = .utilityPanel
            overridden.screens[0].windowWidth = .infinity
            let overriddenResolved = fresh.resolve(overridden, displays: [live1])
            XCTAssertEqual(overriddenResolved.count, 1)
            XCTAssertEqual(overriddenResolved[0].slot, .utilityPanel)
            XCTAssertNil(overriddenResolved[0].windowSize)

            // focusSingle resolves only the first matching screen.
            let focusWS = try XCTUnwrap(fresh.saveWorkspace(
                name: "Focus", route: route, displays: [d1, d2], openOrder: [2, 1], arrangement: .focusSingle
            ))
            XCTAssertEqual(focusWS.screens.count, 2)
            XCTAssertEqual(focusWS.restoredScreenCount, 1, "The panel must not promise two screens")
            let focusResolved = fresh.resolve(focusWS, displays: [d1, d2])
            XCTAssertEqual(focusResolved.map(\.displayID), [2])
            XCTAssertEqual(focusResolved.map(\.slot), [.trailing])
            let focusFallback = fresh.resolve(focusWS, displays: [d1])
            XCTAssertEqual(focusFallback.map(\.displayID), [1])
            XCTAssertEqual(focusFallback.map(\.slot), [.trailing])

            // Ambiguous signature fallback never picks an arbitrary display.
            let dupWS = try XCTUnwrap(fresh.saveWorkspace(
                name: "Dup",
                route: route,
                displays: [locatedDisplay(1, name: "Identical"), locatedDisplay(2, name: "Identical")],
                openOrder: [1, 2]
            ))
            XCTAssertEqual(fresh.resolve(dupWS, displays: [locatedDisplay(10, name: "Identical")]), [])
        }
    }

    func testMalformedOversizedAndInvalidV2PayloadsFailClosed() throws {
        try withDefaults { defaults in
            let store = SavedScreenSetStore(defaults: defaults)
            let d1 = locatedDisplay(1)
            _ = try XCTUnwrap(store.saveWorkspace(
                name: "Valid",
                route: route,
                displays: [d1],
                openOrder: [1],
                windowSizes: [1: CGSize(width: 1200, height: 800)],
                screenOptions: [1: SavedWorkspace.ScreenOptions(interactionMode: "direct")],
                setAsDefault: true
            ))
            let data = try XCTUnwrap(defaults.data(forKey: SavedScreenSetStore.workspacesPreferenceKey))

            // Invalid saveWorkspace inputs preserve the persisted payload.
            XCTAssertNil(store.saveWorkspace(name: "", route: route, displays: [d1], openOrder: [1]))
            XCTAssertNil(store.saveWorkspace(name: "   ", route: route, displays: [d1], openOrder: [1]))
            XCTAssertNil(store.saveWorkspace(name: "Bad\tName", route: route, displays: [d1], openOrder: [1]))
            XCTAssertNil(store.saveWorkspace(name: String(repeating: "z", count: 129), route: route, displays: [d1], openOrder: [1]))
            XCTAssertNil(store.saveWorkspace(name: "Empty", route: route, displays: [d1], openOrder: []))
            XCTAssertNil(store.saveWorkspace(name: "Unknown", route: route, displays: [d1], openOrder: [99]))
            XCTAssertNil(store.saveWorkspace(name: "ZeroID", route: route, displays: [locatedDisplay(0)], openOrder: [0]))
            XCTAssertNil(store.saveWorkspace(name: "Dup", route: route, displays: [d1, d1], openOrder: [1]))
            let five = (1...5).map { locatedDisplay(UInt32($0)) }
            XCTAssertNil(store.saveWorkspace(name: "TooMany", route: route, displays: five, openOrder: [1, 2, 3, 4, 5]))
            XCTAssertEqual(defaults.data(forKey: SavedScreenSetStore.workspacesPreferenceKey), data)

            let base = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let baseList = try XCTUnwrap(base["workspaces"] as? [[String: Any]])
            let ws = baseList[0]
            let screens = try XCTUnwrap(ws["screens"] as? [[String: Any]])
            let screen = screens[0]

            var cases: [Data] = [
                Data("not JSON".utf8),
                Data(repeating: 32, count: SavedScreenSetStore.maximumWorkspacesBytes + 1)
            ]

            func appendRecord(_ mutate: (inout [String: Any]) throws -> Void) throws {
                var record = base
                try mutate(&record)
                cases.append(try JSONSerialization.data(withJSONObject: record))
            }

            func appendWorkspace(_ mutate: (inout [String: Any]) throws -> Void) throws {
                try appendRecord { record in
                    var copy = ws
                    try mutate(&copy)
                    record["workspaces"] = [copy]
                }
            }

            func appendScreen(_ mutate: (inout [String: Any]) throws -> Void) throws {
                try appendWorkspace { copy in
                    var s = screen
                    try mutate(&s)
                    copy["screens"] = [s]
                }
            }

            try appendRecord { $0["version"] = 1 }
            try appendRecord { $0["version"] = 99 }
            try appendRecord { $0["workspaces"] = [ws, ws] } // duplicate ID
            try appendRecord { record in
                var second = ws
                second["id"] = UUID().uuidString
                second["isDefault"] = true // two defaults on same route
                record["workspaces"] = [ws, second]
            }
            try appendRecord { record in
                record["workspaces"] = (0...SavedScreenSetStore.maximumWorkspacesPerRoute).map { index -> [String: Any] in
                    var item = ws
                    item["id"] = UUID().uuidString
                    item["name"] = "WS \(index)"
                    item["isDefault"] = false
                    return item
                }
            }

            let invalidRoute = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MacRoute.address("invalid")))
            try appendWorkspace { $0["route"] = invalidRoute }
            try appendWorkspace { $0["name"] = "" }
            try appendWorkspace { $0["name"] = "   " }
            try appendWorkspace { $0["name"] = "a\nb" }
            try appendWorkspace { $0["name"] = String(repeating: "a", count: 129) }
            try appendWorkspace { $0["symbol"] = "" }
            try appendWorkspace { $0["symbol"] = "bad symbol" }
            try appendWorkspace { $0["arrangement"] = "diagonal" }
            try appendWorkspace { $0["screens"] = [] }
            try appendWorkspace { $0["screens"] = [screen, screen] }
            try appendWorkspace { $0["screens"] = Array(repeating: screen, count: 5) }

            try appendScreen { $0["width"] = 0 }
            try appendScreen { $0["windowWidth"] = 99 }
            try appendScreen { $0["windowHeight"] = 4097 }
            try appendScreen { $0.removeValue(forKey: "windowHeight") }
            try appendScreen { $0.removeValue(forKey: "windowWidth") }
            try appendScreen { $0["slot"] = "behind" }
            try appendScreen { $0["options"] = ["interactionMode": "", "focusView": false, "compactChrome": false, "dimSurroundings": false] }
            try appendScreen { $0["options"] = ["interactionMode": "a b", "focusView": false, "compactChrome": false, "dimSurroundings": false] }
            try appendScreen { $0["options"] = ["interactionMode": String(repeating: "m", count: 33), "focusView": false, "compactChrome": false, "dimSurroundings": false] }

            for bytes in cases {
                defaults.set(bytes, forKey: SavedScreenSetStore.workspacesPreferenceKey)
                let fresh = SavedScreenSetStore(defaults: defaults)
                XCTAssertTrue(fresh.workspaces.isEmpty)
                XCTAssertTrue(fresh.workspaces(for: route).isEmpty)
                XCTAssertNil(fresh.defaultWorkspace(for: route))
            }

            // Non-Data preference value also fails closed.
            defaults.set("wrong type", forKey: SavedScreenSetStore.workspacesPreferenceKey)
            XCTAssertTrue(SavedScreenSetStore(defaults: defaults).workspaces.isEmpty)
        }
    }
}
