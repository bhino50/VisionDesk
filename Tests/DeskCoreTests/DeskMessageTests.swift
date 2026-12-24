import DeskCore
import Foundation
import XCTest

final class DeskMessageTests: XCTestCase {
    func testClipboardSyncMessagesAreOptionalBoundedAndScoped() throws {
        XCTAssertEqual(DeskMessage.maximumClipboardBytes, 64 * 1_024)
        let id = UUID().uuidString
        for flag in [true, false] {
            let offer = DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                    clipboardSync: flag)
            XCTAssertTrue(offer.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(offer)), offer)
        }
        XCTAssertFalse(DeskMessage(kind: "capabilities", clipboardSync: true).isValid)

        let legacy = try JSONDecoder().decode(DeskMessage.self, from: Data(#"{"version":1,"kind":"capabilities","videoCodec":"h264"}"#.utf8))
        XCTAssertNil(legacy.clipboardSync)
        XCTAssertNil(legacy.clipboardText)
        XCTAssertNil(legacy.clipboardRequestID)
        XCTAssertNil(legacy.systemShortcutKeys)
        XCTAssertTrue(legacy.isValid)

        let validMessages = [
            DeskMessage(kind: "requestClipboard"),
            DeskMessage(kind: "requestClipboard", clipboardRequestID: id),
            DeskMessage(kind: "clipboard", clipboardText: ""),
            DeskMessage(kind: "clipboard", clipboardText: "hello"),
            DeskMessage(kind: "clipboard", clipboardText: "hello", clipboardRequestID: id),
            DeskMessage(kind: "clipboard", clipboardText: String(repeating: "a", count: DeskMessage.maximumClipboardBytes)),
            DeskMessage(kind: "clipboard", clipboardText: String(repeating: "é", count: DeskMessage.maximumClipboardBytes / 2)),
        ]
        for message in validMessages {
            XCTAssertTrue(message.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(message)), message)
        }

        XCTAssertFalse(DeskMessage(kind: "clipboard").isValid)
        XCTAssertFalse(DeskMessage(kind: "clipboard", clipboardRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "clipboard", clipboardText: String(repeating: "a", count: DeskMessage.maximumClipboardBytes + 1)).isValid)
        XCTAssertFalse(DeskMessage(kind: "clipboard", clipboardText: String(repeating: "é", count: DeskMessage.maximumClipboardBytes / 2 + 1)).isValid)

        for badID in ["", "not-a-uuid", String(repeating: "a", count: 65)] {
            XCTAssertFalse(DeskMessage(kind: "requestClipboard", clipboardRequestID: badID).isValid)
            XCTAssertFalse(DeskMessage(kind: "clipboard", clipboardText: "ok", clipboardRequestID: badID).isValid)
        }

        XCTAssertFalse(DeskMessage(kind: "heartbeat", clipboardSync: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "requestClipboard", clipboardSync: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "clipboard", clipboardSync: true, clipboardText: "ok").isValid)
        XCTAssertFalse(DeskMessage(kind: "status", controlEnabled: false, clipboardSync: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, y: 0, action: "move", clipboardSync: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), clipboardSync: true).isValid)

        XCTAssertFalse(DeskMessage(kind: "heartbeat", clipboardText: "ok").isValid)
        XCTAssertFalse(DeskMessage(kind: "requestClipboard", clipboardText: "ok").isValid)
        XCTAssertFalse(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, clipboardText: "ok").isValid)
        XCTAssertFalse(DeskMessage(kind: "status", controlEnabled: false, clipboardText: "ok").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, y: 0, action: "move", clipboardText: "ok").isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), clipboardText: "ok").isValid)

        XCTAssertFalse(DeskMessage(kind: "heartbeat", clipboardRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, clipboardRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "status", controlEnabled: false, clipboardRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "stop", clipboardRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, y: 0, action: "move", clipboardRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), clipboardRequestID: id).isValid)
    }

    func testSystemShortcutKeysAreOptionalScopedAndSeparateFromSupportedKeys() throws {
        let expectedSystemKeys: Set<String> = [
            "cmd+tab", "cmd+shift+tab", "cmd+w", "cmd+t", "cmd+r", "cmd+l",
            "cmd+equal", "cmd+minus", "cmd+0", "ctrl+up", "ctrl+left", "ctrl+right"
        ]
        XCTAssertEqual(DeskMessage.systemKeys, expectedSystemKeys)
        XCTAssertEqual(DeskMessage.supportedKeys, DeskMessage.legacyKeys.union(DeskMessage.extendedKeys))
        XCTAssertTrue(DeskMessage.supportedKeys.isDisjoint(with: DeskMessage.systemKeys))
        XCTAssertEqual(DeskMessage.allSupportedKeys, DeskMessage.supportedKeys.union(DeskMessage.systemKeys))

        for flag in [true, false] {
            let offer = DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                    systemShortcutKeys: flag)
            XCTAssertTrue(offer.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(offer)), offer)
        }
        XCTAssertFalse(DeskMessage(kind: "capabilities", systemShortcutKeys: true).isValid)

        XCTAssertFalse(DeskMessage(kind: "heartbeat", systemShortcutKeys: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "stop", systemShortcutKeys: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "status", controlEnabled: false, systemShortcutKeys: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "requestClipboard", systemShortcutKeys: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "clipboard", clipboardText: "ok", systemShortcutKeys: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "key", text: "cmd+tab", systemShortcutKeys: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), systemShortcutKeys: true).isValid)

        for key in DeskMessage.allSupportedKeys {
            XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, action: "key", text: key).isValid)
        }
        for key in DeskMessage.systemKeys {
            XCTAssertFalse(DeskMessage(kind: "input", action: "key", text: key).isValid)
            XCTAssertFalse(DeskMessage(kind: "input", displayID: 0, action: "key", text: key).isValid)
        }
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "key", text: "cmd+q").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "key", text: "cmd+option+esc").isValid)
    }

    func testStopAcknowledgementsAreOptionalBoundedAndScoped() throws {
        let id = UUID().uuidString
        for flag in [true, false] {
            let offer = DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                    stopAcknowledgements: flag)
            XCTAssertTrue(offer.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(offer)), offer)
        }
        let legacy = try JSONDecoder().decode(DeskMessage.self, from: Data(#"{"version":1,"kind":"capabilities","videoCodec":"h264"}"#.utf8))
        XCTAssertNil(legacy.stopAcknowledgements)
        XCTAssertTrue(legacy.isValid)

        let stop = DeskMessage(kind: "stop", stopRequestID: id)
        let ack = DeskMessage(kind: "status", controlEnabled: false, stopRequestID: id)
        for message in [stop, ack, DeskMessage(kind: "stop")] {
            XCTAssertTrue(message.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(message)), message)
        }
        XCTAssertFalse(DeskMessage(kind: "status", stopRequestID: id).isValid,
                       "Status acknowledgements must retain a field older peers understand")
        for badID in ["", "not-a-uuid", String(repeating: "a", count: 65)] {
            XCTAssertFalse(DeskMessage(kind: "stop", stopRequestID: badID).isValid)
            XCTAssertFalse(DeskMessage(kind: "status", controlEnabled: false, stopRequestID: badID).isValid)
        }
        XCTAssertFalse(DeskMessage(kind: "heartbeat", stopAcknowledgements: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "stop", stopAcknowledgements: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "status", controlEnabled: false, stopAcknowledgements: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), stopAcknowledgements: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", stopRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, stopRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, y: 0, action: "move", stopRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), stopRequestID: id).isValid)
    }

    func testActionIsScopedToInputAndBounded() {
        XCTAssertFalse(DeskMessage(kind: "heartbeat", action: "move").isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", action: String(repeating: "a", count: 65)).isValid)
        XCTAssertFalse(DeskMessage(kind: "stop", action: "leftUp").isValid)
        XCTAssertFalse(DeskMessage(kind: "status", action: "move", controlEnabled: false).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), action: "move").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, y: 0, action: String(repeating: "a", count: 65)).isValid)
    }

    func testWindowPacingAcceptsOnlyBoundedUniqueScreenIdentifiers() throws {
        for ids: [UInt32] in [[], [11], [11, 22, 33, 44]] {
            let demand = DeskMessage(kind: "displayDemand", fullSizeDisplayIDs: ids)
            XCTAssertTrue(demand.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(demand)), demand)
        }
        XCTAssertFalse(DeskMessage(kind: "heartbeat", windowPacing: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, y: 1, action: "move", fullSizeDisplayIDs: [1]).isValid)
        XCTAssertFalse(DeskMessage(kind: "displayDemand", fullSizeDisplayIDs: [1, 2, 3, 4, 5]).isValid)
        XCTAssertFalse(DeskMessage(kind: "displayDemand", fullSizeDisplayIDs: [1, 1]).isValid)
        XCTAssertFalse(DeskMessage(kind: "displayDemand", fullSizeDisplayIDs: [0]).isValid)
        XCTAssertFalse(DeskMessage(kind: "displayDemand", controlEnabled: true, fullSizeDisplayIDs: []).isValid)
    }

    func testAtomicClickNeedsARealPointAndOptInIsOnlyForCapabilities() throws {
        let click = DeskMessage(kind: "input", displayID: 4, x: 0.5, y: 1, action: "primaryClick")
        XCTAssertTrue(click.isValid)
        XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(click)), click)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 4, x: 0.5, action: "primaryClick").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 4, x: 0.5, y: 1, action: "primaryClick", text: "x").isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", atomicClicks: true).isValid)
        XCTAssertTrue(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, atomicClicks: true).isValid)
    }

    func testFrameFeedbackIsOptInScopedAndBounded() throws {
        let offer = DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, frameFeedback: true)
        let receipt = DeskMessage(kind: "frameReceipt", displayID: 42, decodedSequence: 0)
        for message in [offer, receipt] {
            XCTAssertTrue(message.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(message)), message)
        }
        let old = try JSONDecoder().decode(DeskMessage.self, from: Data(#"{"version":1,"kind":"capabilities","videoCodec":"h264"}"#.utf8))
        XCTAssertNil(old.frameFeedback)
        XCTAssertTrue(old.isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", frameFeedback: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", decodedSequence: 1).isValid)
        XCTAssertFalse(DeskMessage(kind: "frameReceipt", displayID: 2).isValid)
        XCTAssertFalse(DeskMessage(kind: "frameReceipt", displayID: 0, decodedSequence: 1).isValid)
        XCTAssertFalse(DeskMessage(kind: "frameReceipt", displayID: 1, action: "leftUp", decodedSequence: 1).isValid)
        XCTAssertFalse(DeskMessage(kind: "frameReceipt", displayID: 1, decodedSequence: EncodedVideoFrame.maximumSequence + 1).isValid)
    }

    func testExtendedKeyboardCapabilityIsOptionalAndScoped() throws {
        let offer = DeskMessage.extendedKeyboardCapabilities
        XCTAssertTrue(offer.isValid)
        XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(offer)), offer)
        let oldOffer = try JSONDecoder().decode(DeskMessage.self, from: Data(#"{"version":1,"kind":"capabilities","videoCodec":"h264"}"#.utf8))
        XCTAssertNil(oldOffer.extendedKeyboardKeys)
        XCTAssertTrue(oldOffer.isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", extendedKeyboardKeys: true).isValid)
        XCTAssertTrue(DeskMessage.legacyKeys.isDisjoint(with: DeskMessage.extendedKeys))
        for key in ["cmd+x", "cmd+s", "cmd+f", "shift+tab", "option+shift+left", "cmd+shift+down"] {
            XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, action: "key", text: key).isValid)
        }
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "key", text: "cmd+execute").isValid)
    }

    func testGestureTestModeOnlySupplementsAnExistingStatus() {
        for value in [false, true] {
            XCTAssertTrue(DeskMessage(kind: "status", controlEnabled: false, testMode: value).isValid)
            XCTAssertTrue(DeskMessage(kind: "status", controlEnabled: true, testMode: value).isValid)
            XCTAssertFalse(DeskMessage(kind: "status", testMode: value).isValid,
                           "Older peers must still receive a valid status when ignoring the flag")
            XCTAssertFalse(DeskMessage(kind: "heartbeat", testMode: value).isValid)
            XCTAssertFalse(DeskMessage(kind: "requestControl", testMode: value).isValid)
            XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "text", text: "hi", testMode: value).isValid)
            XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data([1]), testMode: value).isValid)
        }
    }

    func testKeyboardAcknowledgementsAreOptionalBoundedAndScoped() throws {
        let id = UUID().uuidString
        let offer = DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec, keyboardAcknowledgements: true)
        XCTAssertTrue(offer.isValid)
        XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, action: "text", text: "hello", keyboardRequestID: id).isValid)
        for result in ["posted", "busy", "rejected", "uncertain"] {
            let receipt = DeskMessage(kind: "keyboardResult", keyboardRequestID: id, keyboardResult: result)
            XCTAssertTrue(receipt.isValid)
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(receipt)).keyboardResult, result)
        }
        XCTAssertFalse(DeskMessage(kind: "keyboardResult", keyboardResult: "posted").isValid)
        XCTAssertFalse(DeskMessage(kind: "keyboardResult", keyboardRequestID: "not-a-uuid", keyboardResult: "posted").isValid)
        XCTAssertFalse(DeskMessage(kind: "keyboardResult", keyboardRequestID: id, keyboardResult: "unknown").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0.5, y: 0.5, action: "move", keyboardRequestID: id).isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", keyboardAcknowledgements: true).isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", keyboardResult: "posted").isValid)
        XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, action: "text", text: "legacy").isValid)
    }

    private func display(_ id: UInt32 = 1) -> DisplayInfo {
        DisplayInfo(id: id, name: "Display \(id)", width: 3_840, height: 2_160, originX: -1_920, originY: -200, pointWidth: 1_920, pointHeight: 1_080)
    }

    func testCoordinateMappingHonorsNegativeOriginsRetinaScaleAndEdges() throws {
        let info = display()
        XCTAssertEqual(try XCTUnwrap(info.point(x: 0, y: 0)), CGPoint(x: -1_920, y: -200))
        XCTAssertEqual(try XCTUnwrap(info.point(x: 1, y: 1)), CGPoint(x: -1, y: 879))
        XCTAssertEqual(try XCTUnwrap(info.point(x: 0.5, y: 0.5)), CGPoint(x: -960.5, y: 339.5))
    }

    func testInvalidCoordinatesAndGeometryCannotProducePointerPositions() {
        for coordinate in [-0.01, 1.01, Double.nan, .infinity, -.infinity] {
            XCTAssertNil(display().point(x: coordinate, y: 0.5))
            XCTAssertNil(display().point(x: 0.5, y: coordinate))
        }
        var info = display()
        info.pointWidth = 0
        XCTAssertFalse(info.isValid)
        XCTAssertNil(info.point(x: 0.5, y: 0.5))
        info = display()
        info.originY = .nan
        XCTAssertFalse(info.isValid)
    }

    func testDisplayListAllowsAtMostFourUniquePhysicalDisplays() {
        XCTAssertTrue(DeskMessage(kind: "displays", displays: (1...4).map { display(UInt32($0)) }).isValid)
        XCTAssertTrue(DeskMessage(kind: "displays", displays: []).isValid)
        XCTAssertFalse(DeskMessage(kind: "displays", displays: (1...5).map { display(UInt32($0)) }).isValid)
        XCTAssertFalse(DeskMessage(kind: "displays", displays: [display(), display()]).isValid)
        XCTAssertFalse(DeskMessage(kind: "displays").isValid)
    }

    func testInputRequiresTargetAndKnownActionWithValidPayload() {
        for action in ["move", "leftDown", "leftUp", "rightClick", "doubleClick"] {
            XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, x: 0, y: 1, action: action).isValid)
            XCTAssertFalse(DeskMessage(kind: "input", x: 0, y: 1, action: action).isValid)
            XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, action: action).isValid)
        }
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: 0, y: 0, action: "execute").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: .infinity, y: 0, action: "move").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 0, x: 0, y: 0, action: "move").isValid)
    }

    func testScrollTextAndKeysRequireDisplayAndBoundedPayloads() {
        XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, action: "scroll", deltaX: -2_000, deltaY: 2_000).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "scroll", deltaX: .nan, deltaY: 0).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "scroll", deltaX: 0, deltaY: 2_001).isValid)
        XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, action: "text", text: String(repeating: "é", count: 2_048)).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "text", text: String(repeating: "é", count: 2_049)).isValid)
        XCTAssertFalse(DeskMessage(kind: "input", action: "text", text: "hello").isValid)
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, x: -1, action: "text", text: "hello").isValid)
        for key in DeskMessage.supportedKeys {
            XCTAssertTrue(DeskMessage(kind: "input", displayID: 1, action: "key", text: key).isValid)
        }
        XCTAssertFalse(DeskMessage(kind: "input", displayID: 1, action: "key", text: "cmd+q").isValid)
    }

    func testVersionKindsAndBinaryAttachmentsAreValidated() {
        XCTAssertFalse(DeskMessage(version: 2, kind: "heartbeat").isValid)
        XCTAssertFalse(DeskMessage(kind: "unknown").isValid)
        XCTAssertFalse(DeskMessage(kind: "heartbeat", jpeg: Data([1])).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data()).isValid)
        XCTAssertFalse(DeskMessage(kind: "frame", displayID: 1, jpeg: Data(repeating: 0, count: DeskMessage.maximumJPEGBytes + 1)).isValid)
        XCTAssertTrue(DeskMessage(kind: "status", controlEnabled: false).isValid)
        XCTAssertFalse(DeskMessage(kind: "status").isValid)
    }

    func testCodableRoundTripPreservesDisplayMetadataAndControlState() throws {
        let messages = [DeskMessage(kind: "displays", displays: [display()]), DeskMessage(kind: "status", status: "Ready", controlEnabled: true)]
        for message in messages {
            XCTAssertEqual(try JSONDecoder().decode(DeskMessage.self, from: JSONEncoder().encode(message)), message)
        }
    }
}
