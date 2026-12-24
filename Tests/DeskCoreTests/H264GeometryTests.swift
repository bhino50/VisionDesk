import XCTest
@testable import DeskCore

final class H264GeometryTests: XCTestCase {
    /// Encodes just the bounded SPS prefix that determines allocation and crop geometry.
    private func sps(widthMB: Int, heightMB: Int, profile: Int = 66, bottomCrop: Int = 0, references: Int = 1) -> Data {
        var bits = ""
        func fixed(_ n: Int, _ count: Int) { bits += String(repeating: "0", count: max(0, count - String(n, radix: 2).count)) + String(n, radix: 2) }
        func ue(_ n: Int) { let word = String(n + 1, radix: 2); bits += String(repeating: "0", count: word.count - 1) + word }
        fixed(profile, 8); fixed(0, 8); fixed(40, 8); ue(0)
        if profile == 100 { ue(1); ue(0); ue(0); fixed(0, 1); fixed(0, 1) }
        ue(0); ue(0); ue(0); ue(references); fixed(0, 1)
        ue(widthMB - 1); ue(heightMB - 1); fixed(1, 1); fixed(1, 1)
        fixed(bottomCrop == 0 ? 0 : 1, 1)
        if bottomCrop > 0 { ue(0); ue(0); ue(0); ue(bottomCrop) }
        bits += "1"
        while !bits.count.isMultiple(of: 8) { bits += "0" }
        let chars = Array(bits)
        var result = Data([0x67]), zeroCount = 0
        for index in stride(from: 0, to: chars.count, by: 8) {
            let byte = UInt8(String(chars[index..<index + 8]), radix: 2)!
            if zeroCount >= 2 && byte <= 3 { result.append(3); zeroCount = 0 }
            result.append(byte); zeroCount = byte == 0 ? zeroCount + 1 : 0
        }
        return result
    }

    func testBaselineMainAndHighAllowPadded1080Geometry() throws {
        for profile in [66, 77, 100] {
            let value = try XCTUnwrap(H264Geometry(sps: sps(widthMB: 120, heightMB: 68, profile: profile, bottomCrop: 4)))
            XCTAssertEqual(value.codedWidth, 1920); XCTAssertEqual(value.codedHeight, 1088)
            XCTAssertEqual(value.visibleWidth, 1920); XCTAssertEqual(value.visibleHeight, 1080)
        }
    }

    func testReferenceCountIsRetainedButDoesNotUnderestimateReorderStorage() throws {
        for references in [0, 1, 16] {
            let geometry = try XCTUnwrap(H264Geometry(sps: sps(widthMB: 160, heightMB: 90, references: references)))
            XCTAssertEqual(geometry.maximumReferenceFrames, references)
            XCTAssertEqual(geometry.decoderReservationBytes, 2560 * 1440 * 32)
        }
        XCTAssertNil(H264Geometry(sps: sps(widthMB: 160, heightMB: 90, references: 17)))
    }

    func testBudgetAdmitsValidatedMixedSharpDisplaysAndReleasesAllCapacity() throws {
        let budget = H264DecoderBudget()
        var leases: [H264DecoderBudget.Reservation] = []
        for (width, height) in [(2560,1440),(2560,1440),(2160,3840),(2160,3840)] {
            let geometry = try XCTUnwrap(H264Geometry(sps: sps(widthMB: width / 16, heightMB: height / 16)))
            leases.append(try XCTUnwrap(budget.reserve(for: geometry)))
        }
        XCTAssertEqual(budget.reservedBytes, 766_771_200)
        leases.forEach { $0.release(); $0.release() }
        XCTAssertEqual(budget.reservedBytes, 0, "Explicit release is idempotent.")
        leases.removeAll()
        XCTAssertEqual(budget.reservedBytes, 0)
    }

    func testBudgetRejectsLargestSingleStreamAndFourLargePortraits() throws {
        let budget = H264DecoderBudget()
        let largest = try XCTUnwrap(H264Geometry(sps: sps(widthMB: 256, heightMB: 128)))
        var leases: [H264DecoderBudget.Reservation] = []
        for _ in 0..<3 { leases.append(try XCTUnwrap(budget.reserve(for: largest))) }
        XCTAssertNil(budget.reserve(for: largest), "Four 256 MiB sessions exceed aggregate capacity.")
        leases.removeAll()
        XCTAssertEqual(budget.reservedBytes, 0, "Deinit releases reservations.")
        let tooLarge = try XCTUnwrap(H264Geometry(sps: sps(widthMB: 256, heightMB: 129)))
        XCTAssertNil(budget.reserve(for: tooLarge), "A legal wire geometry can exceed the per-session budget.")
        XCTAssertEqual(budget.reservedBytes, 0)
    }

    func testConcurrentReservationsCannotOversubscribeAndReleasedCapacityCanBeReused() throws {
        let geometry = try XCTUnwrap(H264Geometry(sps: sps(widthMB: 160, heightMB: 90)))
        let budget = H264DecoderBudget(limit: geometry.decoderReservationBytes * 4)
        let lock = NSLock()
        var leases: [H264DecoderBudget.Reservation] = []
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            if let lease = budget.reserve(for: geometry) {
                lock.lock(); leases.append(lease); lock.unlock()
            }
        }
        XCTAssertEqual(leases.count, 4)
        XCTAssertEqual(budget.reservedBytes, geometry.decoderReservationBytes * 4)
        leases.removeAll()
        XCTAssertEqual(budget.reservedBytes, 0)
        let replacement = try XCTUnwrap(budget.reserve(for: geometry))
        replacement.release()
        XCTAssertEqual(budget.reservedBytes, 0)
    }

    func testCodedAllocationIsBoundedEvenWhenCropWouldFit() {
        XCTAssertNil(H264Geometry(sps: sps(widthMB: 512, heightMB: 512, bottomCrop: 4000)))
        XCTAssertNil(H264Geometry(sps: sps(widthMB: 513, heightMB: 4)))
        XCTAssertNil(H264Geometry(sps: sps(widthMB: 4, heightMB: 4, bottomCrop: 32)))
    }

    func testRealHardwareHighProfileSPS() throws {
        let value = try XCTUnwrap(H264Geometry(sps: XCTUnwrap(Data(base64Encoded: "J2QAFKxWgw3gQYRQ"))))
        XCTAssertEqual(value.visibleWidth, 64); XCTAssertEqual(value.visibleHeight, 64)
    }

    func testTruncationAndOverlongExpGolombFailClosed() {
        let valid = sps(widthMB: 120, heightMB: 68)
        for end in 0..<4 { XCTAssertNil(H264Geometry(sps: valid.prefix(end))) }
        XCTAssertNil(H264Geometry(sps: Data([0x67, 66, 0, 40]) + Data(repeating: 0, count: 1000)))
        XCTAssertNil(H264Geometry(sps: Data(repeating: 0, count: 1025)))
    }

    func testInlineParameterSetsCannotOverrideTheAdmittedSets() {
        for type: UInt8 in [7, 8, 13, 15, 19, 20, 21] {
            let frame = EncodedVideoFrame(width: 64, height: 64, sequence: 1, isKeyframe: false,
                payload: Data([0, 0, 0, 1, 1, 0, 0, 0, 1, type]))
            XCTAssertFalse(frame.isValid, "NAL type \(type) must not reach a decoder")
        }
    }
}
