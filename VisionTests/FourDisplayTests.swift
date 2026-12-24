import DeskCore
import Foundation
import XCTest
@testable import VisionDesk

/// Exercises four real protocol streams and source-bound input through the production client.
@MainActor
final class FourDisplayTests: XCTestCase {
    /// Real receive callbacks, decoder receipts and input placement run together.
    /// No hardware hand or desktop input is involved. Only ordering, positions
    /// and counts are pass criteria, since wall-clock timing depends on the host.
    func testContactsRemainAccurateWhileFourH264StreamsDecode() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let model = session.model, peer = session.mac
        let ids: [UInt32] = [1, 2, 3, 4]
        let displays = ids.map { id in
            DisplayInfo(id: id, name: "Video \(id)", width: 640, height: 640,
                        originX: Double(id - 1) * 640, originY: 0, pointWidth: 640, pointHeight: 640)
        }
        XCTAssertTrue(peer.publish(displays: displays))
        XCTAssertTrue(peer.send(DeskMessage(kind: "capabilities", videoCodec: DeskMessage.supportedVideoCodec,
                                           frameFeedback: true, atomicClicks: true)))
        XCTAssertTrue(peer.publishStatus("Control enabled", controlEnabled: true))
        try await Loopback.waitUntil { model.displays.count == 4 && model.isMacControlEnabled && model.pointer.supportsAtomicClicks }
        let units = H264Fixture.frames
        let key = try XCTUnwrap(units.first)
        for id in ids { XCTAssertTrue(peer.sendVideo(key, displayID: id)) }
        try await Loopback.waitUntil {
            ids.allSatisfy { model.canControl(displayID: $0) } &&
            peer.received.filter { $0.kind == "frameReceipt" }.count == ids.count
        }

        let surfaces = ids.map { _ in ScreenContacts<Int>() }
        let size = CGSize(width: 800, height: 640)
        var expected: [(UInt32, String, CGPoint)] = []
        var starts: [TimeInterval] = [], arrivals: [TimeInterval] = []
        peer.onInputArrival = { arrivals.append(ProcessInfo.processInfo.systemUptime) }
        defer { peer.onInputArrival = nil }
        for frame in 1...60 {
            var unit = units[frame % units.count]
            unit.sequence = UInt64(frame)
            for id in ids { XCTAssertTrue(peer.sendVideo(unit, displayID: id)) }
            // Two different screen contacts while fresh video travels the opposite way.
            for sample in 0..<2 {
                let serial = (frame - 1) * 2 + sample
                let index = serial % ids.count, id = ids[index]
                let stream = try XCTUnwrap(model.display(id: id))
                let point = CGPoint(x: serial.isMultiple(of: 3) ? 240 : 560,
                                    y: serial.isMultiple(of: 5) ? 480 : 160)
                let at = Double(serial)
                let secondary = serial.isMultiple(of: 7)
                let contacts = surfaces[index]
                let active = contacts.accept(id: serial, phase: .active, location: point, at: at,
                    mode: .direct, generation: stream.inputGeneration, eligible: model.canControl(displayID: id))
                XCTAssertEqual(active, .aim(point))
                starts.append(ProcessInfo.processInfo.systemUptime)
                let event = contacts.accept(id: serial, phase: .ended,
                    location: CGPoint(x: point.x + 3, y: point.y - 2), at: at + (secondary ? 0.8 : 0.06),
                    mode: .direct, generation: stream.inputGeneration, eligible: model.canControl(displayID: id))
                switch event {
                case .tap(let aim):
                    let target = try XCTUnwrap(DisplayGeometry.normalized(aim, in: size, image: stream.imageSize))
                    model.directTapClick(displayID: id, at: target)
                case .secondary(let aim):
                    let target = try XCTUnwrap(DisplayGeometry.normalized(aim, in: size, image: stream.imageSize))
                    model.directSecondaryClick(displayID: id, at: target)
                default:
                    return XCTFail("A valid release was lost during live video.")
                }
                XCTAssertNil(contacts.finishCollection())
                // Independent expectation including the 80 point pillarbox on each side.
                expected.append((id, secondary ? "rightClick" : "primaryClick",
                                 CGPoint(x: (point.x - 80) / 640, y: point.y / 640)))
            }
            try await Loopback.waitUntil {
                arrivals.count >= frame * 2 &&
                peer.received.filter { $0.kind == "frameReceipt" }.count >= (frame + 1) * ids.count
            }
        }
        let inputs = peer.received.filter { $0.kind == "input" }
        XCTAssertEqual(inputs.count, expected.count)
        XCTAssertEqual(arrivals.count, starts.count)
        for (actual, target) in zip(inputs, expected) {
            XCTAssertEqual(actual.displayID, target.0)
            XCTAssertEqual(actual.action, target.1)
            XCTAssertEqual(actual.x, Double(target.2.x))
            XCTAssertEqual(actual.y, Double(target.2.y))
        }
        for id in ids {
            let sequences = peer.received.filter { $0.kind == "frameReceipt" && $0.displayID == id }.compactMap(\.decodedSequence)
            XCTAssertEqual(sequences, (0...60).map(UInt64.init))
        }
        let times = zip(starts, arrivals).map { ($1 - $0) * 1_000 }.sorted()
        guard times.count == 120 else { return XCTFail("Incomplete contact sample") }
        print("CONTACT_VIDEO samples=\(times.count) receipts=244 medianMS=\(times[59]) p95MS=\(times[113])")
    }

    func testFourDistinctFramesRouteInputAndRemovalPreservesRemainingStreams() async throws {
        let session = try await Loopback.discoveredSession()
        defer { session.close() }
        let model = session.model, mac = session.mac
        let sizes = [CGSize(width: 48, height: 30), CGSize(width: 64, height: 36),
                     CGSize(width: 27, height: 48), CGSize(width: 36, height: 64)]
        let ids: [UInt32] = [1, 3, 4, 5]
        let infos = ids.enumerated().map { index, id in
            DisplayInfo(id: id, name: index == 0 ? "Built-in" : "External \(id)",
                        width: Int(sizes[index].width) * 40, height: Int(sizes[index].height) * 40,
                        originX: Double(index) * 1920, originY: 0,
                        pointWidth: Double(sizes[index].width) * 20,
                        pointHeight: Double(sizes[index].height) * 20)
        }
        XCTAssertTrue(mac.publish(displays: infos))
        XCTAssertTrue(mac.publishStatus("Mac control enabled", controlEnabled: true))
        try await Loopback.waitUntil { model.displays.count == 4 && model.isMacControlEnabled }
        for (index, id) in ids.enumerated() {
            let frame = try XCTUnwrap(DeskFixtures.jpeg(width: Int(sizes[index].width),
                                                      height: Int(sizes[index].height)))
            XCTAssertTrue(mac.sendFrame(frame, displayID: id))
        }
        try await Loopback.waitUntil { ids.allSatisfy { model.canControl(displayID: $0) } }
        let streams = try ids.map { try XCTUnwrap(model.display(id: $0)) }
        for (index, stream) in streams.enumerated() {
            XCTAssertEqual(stream.image?.size, sizes[index], "Each source must decode its own pixel grid.")
            let point = CGPoint(x: 0.2 + Double(index) * 0.1, y: 0.7 - Double(index) * 0.1)
            let previous = mac.received.filter { $0.kind == "input" }.count
            model.placePointer(displayID: stream.id, at: point)
            model.clickAtLastPointer(displayID: stream.id)
            try await Loopback.waitUntil { mac.received.filter { $0.kind == "input" }.count >= previous + 4 }
            let inputs = Array(mac.received.filter { $0.kind == "input" }.dropFirst(previous))
            XCTAssertEqual(inputs.compactMap(\.action), ["move", "move", "leftDown", "leftUp"])
            for message in inputs {
                XCTAssertEqual(message.displayID, stream.id)
                XCTAssertEqual(try XCTUnwrap(message.x), point.x, accuracy: 1e-9)
                XCTAssertEqual(try XCTUnwrap(message.y), point.y, accuracy: 1e-9)
            }
        }

        XCTAssertTrue(mac.publish(displays: Array(infos.dropLast())))
        try await Loopback.waitUntil { model.displays.count == 3 }
        XCTAssertNil(streams[3].image)
        XCTAssertFalse(model.canControl(displayID: 5))
        let previous = mac.actions.count
        model.placePointer(displayID: 5, at: CGPoint(x: 0.4, y: 0.5))
        model.clickAtLastPointer(displayID: 5)
        model.tapClick(displayID: 5, at: CGPoint(x: 0.4, y: 0.5))
        try await Loopback.pause(0.3)
        XCTAssertEqual(mac.actions.count, previous, "A removed source cannot send stale input.")
        for (index, id) in ids.dropLast().enumerated() {
            XCTAssertTrue(model.display(id: id) === streams[index], "Hotplug preserves unaffected window streams.")
            XCTAssertEqual(streams[index].image?.size, sizes[index])
            XCTAssertTrue(model.canControl(displayID: id))
        }
        let updated = try XCTUnwrap(DeskFixtures.jpeg(width: 32, height: 18))
        XCTAssertTrue(mac.sendFrame(updated, displayID: 3))
        try await Loopback.waitUntil { streams[1].image?.size == CGSize(width: 32, height: 18) }
        XCTAssertEqual(streams[0].image?.size, sizes[0])
        XCTAssertEqual(streams[2].image?.size, sizes[2])
    }
}
