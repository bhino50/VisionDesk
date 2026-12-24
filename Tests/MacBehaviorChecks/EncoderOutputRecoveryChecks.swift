import Foundation
import CoreMedia
import DeskCore

@MainActor
func runEncoderOutputRecoveryChecks(_ runner: CheckRunner) async {
    await runner.check("Encoded payloads outlive callbacks and preserve fragmented data") {
        let first = Data(repeating: 0x61, count: 127)
        let last = Data(repeating: 0x72, count: 129)
        var payload: Data?
        weak var encodedBlock: CMBlockBuffer?
        try autoreleasepool {
            let block = try makeEncodedBlock([first])
            encodedBlock = block
            payload = H264Encoder.payloadBytes(from: block)
        }
        runner.expect(encodedBlock != nil, "contiguous bytes keep their CoreMedia owner after the callback")
        runner.expectEqual(payload, first, "delayed consumers see the complete original payload")
        payload = nil
        runner.expect(encodedBlock == nil, "finishing delivery releases the CoreMedia owner")

        let fragmented = try makeEncodedBlock([first, last])
        runner.expect(!CMBlockBufferIsRangeContiguous(fragmented, atOffset: 0, length: 0),
                      "the fixture must span disjoint blocks")
        runner.expectEqual(H264Encoder.payloadBytes(from: fragmented), first + last,
                           "fragmented bytes are gathered in order")
        let oversized = try makeEncodedBlock([Data(count: EncodedVideoFrame.maximumPayloadBytes + 1)])
        runner.expect(H264Encoder.payloadBytes(from: oversized) == nil, "refuse a payload past the wire cap")
    }
    await runner.check("Encoder callback and parsing failures trigger fallback once") {
        var recovery = EncoderOutputRecovery()
        let limit = EncoderOutputRecovery.maximumConsecutiveFailures
        for _ in 1..<limit {
            runner.expectEqual(recovery.record(usable: false), .retry, "isolated failures request repair")
        }
        runner.expectEqual(recovery.record(usable: false), .fail, "persistent failures notify the existing JPEG fallback path")
        for _ in 0..<limit {
            runner.expectEqual(recovery.record(usable: false), .ignore, "queued failures cannot repeatedly degrade the host")
        }
        runner.expectEqual(recovery.record(usable: true), .ignore, "late output cannot revive a failed encoder")
    }
    await runner.check("Frames skipped to stay within the bitrate are not encoder failures") {
        var recovery = EncoderOutputRecovery(maximumSkips: 90)
        for _ in 0..<10 {
            for _ in 0..<60 { runner.expect(recovery.recordSkip(), "a long skip run needs no keyframe or fallback") }
            runner.expectEqual(recovery.record(usable: true), .deliver, "the next frame is delivered normally")
        }
        for _ in 0..<90 { _ = recovery.recordSkip() }
        runner.expect(!recovery.recordSkip(), "an encoder that never lets anything through is treated as failed")
        runner.expectEqual(recovery.record(usable: false), .retry, "and starts the bounded repair")
    }
    await runner.check("Usable encoder output resets consecutive callback failures") {
        var recovery = EncoderOutputRecovery()
        for _ in 0..<3 {
            for _ in 1..<EncoderOutputRecovery.maximumConsecutiveFailures {
                runner.expectEqual(recovery.record(usable: false), .retry, "a repairable run remains recoverable")
            }
            runner.expectEqual(recovery.record(usable: true), .deliver, "real output clears the run")
        }
    }
}

private func makeEncodedBlock(_ fragments: [Data]) throws -> CMBlockBuffer {
    var result: CMBlockBuffer?
    guard CMBlockBufferCreateEmpty(allocator: nil, capacity: UInt32(fragments.count),
                                   flags: 0, blockBufferOut: &result) == noErr, let result else {
        throw CheckError.preparationAbandoned
    }
    var offset = 0
    for fragment in fragments {
        guard CMBlockBufferAppendMemoryBlock(result, memoryBlock: nil, length: fragment.count,
                                             blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                             dataLength: fragment.count, flags: 0) == noErr else {
            throw CheckError.preparationAbandoned
        }
        let status = fragment.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: result,
                                          offsetIntoDestination: offset, dataLength: fragment.count)
        }
        guard status == noErr else { throw CheckError.preparationAbandoned }
        offset += fragment.count
    }
    return result
}
