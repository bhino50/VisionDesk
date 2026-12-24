import Foundation
import CoreVideo
import CoreGraphics
import VideoToolbox
import DeskCore

private func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

private enum CheckError: Error {
    case pixelBuffer(OSStatus)
    case bitmapContext
    case conversion(OSStatus)
}

/// Immutable after construction: VideoToolbox may retain a submitted buffer after encode()
/// returns. Repainting one shared buffer while it is in flight would invalidate this test.
private final class SyntheticFrames: @unchecked Sendable {
    let buffers: [CVPixelBuffer]

    init(width: Int, height: Int) throws {
        buffers = try (0..<4).map { phase in try Self.captureFormat(Self.panel(width: width, height: height, phase: phase)) }
    }

    /// Full pages of small glyph-like marks. Every page differs, the most expensive change to encode.
    init(textPages count: Int, width: Int, height: Int) throws {
        var random = SeededGenerator(state: 0x5EED)
        let alphabet = (0..<26).map { _ in (0..<9).map { _ in UInt8.random(in: 0..<32, using: &random) } }
        buffers = try (0..<count).map { _ in
            var created: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
            guard status == kCVReturnSuccess, let buffer = created else { throw CheckError.pixelBuffer(status) }
            CVPixelBufferLockBaseAddress(buffer, [])
            guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt32.self) else { throw CheckError.bitmapContext }
            let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
            for pixel in 0..<(stride * height) { base[pixel] = 0xFFF4_F4F4 }
            for top in Swift.stride(from: 2, to: height - 11, by: 12) {
                for left in Swift.stride(from: 6, to: width - 8, by: 6) where Int.random(in: 0..<6, using: &random) > 0 {
                    let glyph = alphabet[Int.random(in: 0..<26, using: &random)]
                    for y in 0..<9 { for x in 0..<5 where glyph[y] >> x & 1 == 1 { base[(top + y) * stride + left + x] = 0xFF20_2024 } }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return try Self.captureFormat(buffer)
        }
    }

    /// ScreenCaptureKit delivers this format to the production encoder, not BGRA.
    private static func captureFormat(_ source: CVPixelBuffer) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source),
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        guard status == kCVReturnSuccess, let buffer = created else { throw CheckError.pixelBuffer(status) }
        var transfer: VTPixelTransferSession?
        let made = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        guard made == noErr, let transfer else { throw CheckError.conversion(made) }
        defer { VTPixelTransferSessionInvalidate(transfer) }
        let moved = VTPixelTransferSessionTransferImage(transfer, from: source, to: buffer)
        guard moved == noErr else { throw CheckError.conversion(moved) }
        return buffer
    }

    private static func panel(width: Int, height: Int, phase: Int) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        guard status == kCVReturnSuccess, let buffer = created else { throw CheckError.pixelBuffer(status) }
        let locked = CVPixelBufferLockBaseAddress(buffer, [])
        guard locked == kCVReturnSuccess else { throw CheckError.pixelBuffer(locked) }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw CheckError.bitmapContext }
        context.setFillColor(gray: 0.94, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Fine, deterministic dashboard-like detail plus changing bars and a moving panel.
        // All pixels are generated here; no fonts, windows or desktop content are read.
        for row in stride(from: 0, to: height, by: 32) {
            for column in stride(from: 0, to: width, by: 64) {
                let shade = CGFloat((row / 32 * 7 + column / 64 * 11) % 23) / 23
                context.setFillColor(red: 0.12 + shade * 0.2, green: 0.25 + shade * 0.3,
                                     blue: 0.4 + shade * 0.4, alpha: 1)
                context.fill(CGRect(x: column + 3, y: row + 3, width: 10 + (column + row) % 48, height: 3))
                context.fill(CGRect(x: column + 3, y: row + 11, width: 8 + (column + phase * 13) % 45, height: 5))
            }
        }
        context.setFillColor(red: CGFloat(phase + 1) / 5, green: 0.45, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: width * phase / 5, y: height / 3, width: width / 5, height: height / 5))
        return buffer
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 33)
    }
}

private struct Counts {
    var attempted = 0, accepted = 0, refused = 0, encoded = 0, decoded = 0, invalid = 0, bytes = 0, skipped = 0
    var failures: [String] = []
    var firstRefusedAttemptIndices: [Int] = []

    func since(_ previous: Counts) -> Counts {
        var delta = self
        delta.attempted -= previous.attempted; delta.accepted -= previous.accepted
        delta.refused -= previous.refused; delta.encoded -= previous.encoded
        delta.skipped -= previous.skipped; delta.decoded -= previous.decoded; delta.invalid -= previous.invalid; delta.bytes -= previous.bytes
        delta.failures = Array(failures.dropFirst(previous.failures.count))
        delta.firstRefusedAttemptIndices = firstRefusedAttemptIndices.filter { $0 > previous.attempted }
            .map { $0 - previous.attempted }
        return delta
    }
}

private final class StreamResult: @unchecked Sendable {
    private let lock = NSLock()
    private let outputLock = NSLock()
    private let decoder = H264Decoder()
    let decodeEnabled: Bool
    private var counts = Counts()
    private var submittedAt: [TimeInterval] = []
    private var delays: [Double] = []

    init(decodeEnabled: Bool = true) { self.decodeEnabled = decodeEnabled }

    func willSubmit(at time: TimeInterval) { lock.lock(); submittedAt.append(time); lock.unlock() }

    func recordSubmission(accepted: Bool) {
        lock.lock(); defer { lock.unlock() }
        counts.attempted += 1
        if !accepted, !submittedAt.isEmpty { submittedAt.removeLast() }
        if accepted {
            counts.accepted += 1
        } else {
            counts.refused += 1
            if counts.firstRefusedAttemptIndices.count < 8 { counts.firstRefusedAttemptIndices.append(counts.attempted) }
        }
    }

    func accept(_ unit: H264Encoder.EncodedUnit) {
        // Serial native decode must not hold the accounting lock: otherwise recording the
        // next attempted submission would wait for the receiver and disguise source overload.
        outputLock.lock(); defer { outputLock.unlock() }
        lock.lock()
        let frame = EncodedVideoFrame(width: unit.width, height: unit.height, sequence: UInt64(counts.encoded),
            isKeyframe: unit.isKeyframe, payload: unit.payload, sps: unit.sps, pps: unit.pps)
        counts.encoded += 1; counts.bytes += unit.payload.count
        let submitted = submittedAt.isEmpty ? nil : submittedAt.removeFirst()
        lock.unlock()
        guard frame.isValid else { lock.lock(); counts.invalid += 1; lock.unlock(); return }
        if decodeEnabled, decoder.decode(frame) != nil {
            lock.lock()
            counts.decoded += 1
            if let submitted { delays.append((uptime() - submitted) * 1_000) }
            lock.unlock()
        }
    }

    func fail(_ reason: String) { lock.lock(); counts.failures.append(reason); lock.unlock() }
    func skip() { lock.lock(); counts.skipped += 1; if !submittedAt.isEmpty { submittedAt.removeFirst() }; lock.unlock() }
    func snapshot() -> Counts { lock.lock(); defer { lock.unlock() }; return counts }
    var isComplete: Bool {
        let value = snapshot()
        return value.encoded + value.skipped == value.accepted && (!decodeEnabled || value.decoded == value.encoded)
    }

    func report(elapsed: TimeInterval? = nil, since baseline: Counts = Counts()) -> [String: Any] {
        let value = snapshot().since(baseline)
        var result: [String: Any] = [
            "attempted": value.attempted, "accepted": value.accepted, "refused": value.refused,
            "encoded": value.encoded, "decoded": value.decoded, "invalid": value.invalid,
            "skippedByRateControl": value.skipped, "bytes": value.bytes, "failures": value.failures, "decodeEnabled": decodeEnabled,
            "firstRefusedAttemptIndices": value.firstRefusedAttemptIndices
        ]
        lock.lock(); let ordered = delays.sorted(); lock.unlock()
        if !ordered.isEmpty {
            result["medianEncodeDecodeMilliseconds"] = ordered[(ordered.count - 1) / 2]
            result["p95EncodeDecodeMilliseconds"] = ordered[Int(Double(ordered.count - 1) * 0.95)]
        }
        if let elapsed {
            result["encodedFramesPerSecond"] = Double(value.encoded) / max(elapsed, 0.000_001)
            result["decodedFramesPerSecond"] = Double(value.decoded) / max(elapsed, 0.000_001)
        }
        return result
    }
}

private struct ScenarioResult {
    let success: Bool
    let report: [String: Any]
}

private struct DrainMeasurement: Sendable {
    let perEncoderMilliseconds: [Double]
    let totalMilliseconds: Double
    let mainActorProbeMilliseconds: Double
}

@main struct HardwareVideoChecks {
    private static let sizes = [(1920, 1080), (1080, 1920), (1920, 1080), (1080, 1920)]
    /// Each runs one extra display arrangement in place of the full suite.
    private static let arrangements = ["--single", "--mixed-displays", "--active-window"]

    private struct Stream {
        var fps = H264Encoder.frameRate
        var quality = DisplayQuality.Profile.efficient
        var remote = false
    }

    static func main() async {
        // A native stall must fail this owned diagnostic process instead of hanging a CI job.
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
            FileHandle.standardError.write(Data("Hardware codec checks exceeded the 90-second deadline.\n".utf8))
            exit(2)
        }
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            let known = ["--geometry-probe", "--page-changes"] + arrangements
            guard arguments.isEmpty || (arguments.count == 1 && known.contains(arguments[0])) else {
                FileHandle.standardError.write(Data("Usage: hardware-video-checks [\(known.joined(separator: " | "))]\n".utf8))
                exit(2)
            }
            let result = try await Task.detached(priority: .userInitiated) {
                switch arguments.first {
                case nil: return try await run()
                case "--geometry-probe": return try await geometryProbe()
                case "--page-changes": return try await pageChanges()
                case let mode?: return try await arrangement(mode)
                }
            }.value
            print(String(data: try JSONSerialization.data(withJSONObject: result.report,
                options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
            exit(result.success ? 0 : 1)
        } catch {
            FileHandle.standardError.write(Data("Hardware codec checks failed: \(error)\n".utf8))
            exit(1)
        }
    }

    /// Isolate native dimension support from the four-stream load and lifecycle scenarios.
    /// Every case retires its encoder/decoder before the next; this is a diagnostic matrix,
    /// not an alternative passing route for the full test command.
    private static func geometryProbe() async throws -> ScenarioResult {
        let probes = [(1888, 4476), (1538, 5472), (1728, 4096), (1152, 4096), (1728, 4098), (1728, 4160)]
        var results: [ScenarioResult] = []
        for size in probes {
            results.append(try await scenario(name: "isolated\(size.0)x\(size.1)", sizes: [size], attempts: 30, paced: true))
        }
        let success = results.allSatisfy(\.success)
        return ScenarioResult(success: success, report: [
            "timestamp": ISO8601DateFormatter().string(from: Date()), "synthetic": true,
            "diagnosticOnly": true, "physicalHeadsetVerified": false, "success": success,
            "scenarios": results.map(\.report)
        ])
    }

    /// The sharper sizes and per-window rates that the four-stream suite does not use.
    private static func arrangement(_ mode: String) async throws -> ScenarioResult {
        let sources = mode == "--single" ? [(2560, 1440)] : [(4112, 2658), (1080, 1920), (2560, 1440), (1440, 2560)]
        let sizes = try sources.map { source in
            let size = try DisplayCaptureSize(pixelWidth: source.0, aspectWidth: source.0, aspectHeight: source.1,
                                              format: .h264, quality: .sharp)
            return (size.width, size.height)
        }
        let streams = sizes.indices.map { index -> Stream in
            let fps = mode == "--active-window"
                ? VideoPacer.requestedRate(id: UInt32(index + 1), displays: [1, 2, 3, 4], expanded: [1], remote: false, quality: .sharperText)
                : (mode == "--single" ? 60 : 30)
            return Stream(fps: fps, quality: .sharp)
        }
        return try await scenario(name: String(mode.dropFirst(2)), sizes: sizes, attempts: 300, paced: true, streams: streams)
    }

    /// A private VPN stream whose whole page changes five times a second must stay smooth.
    private static func pageChanges() async throws -> ScenarioResult {
        let pages = try SyntheticFrames(textPages: 6, width: 1920, height: 1080)
        return try await scenario(name: "remotePageChanges", sizes: [(1920, 1080)], attempts: 120, paced: true,
                                  streams: [Stream(remote: true)], content: [pages], ticksPerPicture: 6)
    }

    private static func run() async throws -> ScenarioResult {
        let paced = try await scenario(name: "pacedFourStreams", sizes: sizes, attempts: 150, paced: true)
        let overloaded = try await scenario(name: "boundedAdmissionOverload", sizes: sizes, attempts: 1_024, paced: false)
        let nativeTallSizes = [(2160, 5120), (2160, 7680)]
        let safeTallSizes = try nativeTallSizes.map { size in
            let safe = try DisplayCaptureSize(pixelWidth: size.0, aspectWidth: size.0, aspectHeight: size.1, format: .h264)
            return (safe.width, safe.height)
        }
        var edge: [ScenarioResult] = []
        for (index, size) in safeTallSizes.enumerated() {
            let native = nativeTallSizes[index]
            edge.append(try await scenario(name: "safeTallGeometry\(native.0)x\(native.1)", sizes: [size], attempts: 30, paced: true))
        }
        edge.append(try await pageChanges())
        let stop = try await stopRestartMeasurements()
        let success = paced.success && overloaded.success && edge.allSatisfy(\.success) && stop.success
        return ScenarioResult(success: success, report: [
            "timestamp": ISO8601DateFormatter().string(from: Date()), "synthetic": true,
            "physicalHeadsetVerified": false, "desktopCaptured": false, "inputPosted": false,
            "pixelsSaved": false, "success": success,
            "successCriteria": "Every cold-start attempt is accounted for, and every accepted frame decodes. Steady-state paced scenarios accept every attempt (at least 95% above 30 fps) and decode at least 95%, counting frames the encoder skipped to hold its bitrate; overload refuses work and drains every accepted frame; repeated stops reject later submissions and emit no late output. Throughput and drain latency are measurements, not machine-specific pass/fail thresholds.",
            "limitations": "Codec-only synthetic tests. No ScreenCaptureKit, transport, SwiftUI rendering, physical headset, or long-session leak measurement. Stop responsiveness is measured and reported separately from functional success.",
            "scenarios": [paced.report, overloaded.report] + edge.map(\.report), "stopRestart": stop.report
        ])
    }

    private static func makeFrames(sizes: [(Int, Int)]) throws -> [SyntheticFrames] {
        var cached: [String: SyntheticFrames] = [:]
        return try sizes.map { size in
            let key = "\(size.0)x\(size.1)"
            if let existing = cached[key] { return existing }
            let created = try SyntheticFrames(width: size.0, height: size.1)
            cached[key] = created
            return created
        }
    }

    private static func makeEncoders(sizes: [(Int, Int)], results: [StreamResult], streams: [Stream]? = nil) throws -> [H264Encoder] {
        try sizes.enumerated().map { index, size in
            let result = results[index]
            let stream = streams?[index] ?? Stream()
            return try H264Encoder(width: size.0, height: size.1, quality: stream.quality,
                framesPerSecond: stream.fps, remote: stream.remote,
                onEncoded: { result.accept($0) }, onFailure: { result.fail($0) }, onFrameSkipped: { result.skip() })
        }
    }

    /// `clock` is the fastest stream's rate; slower streams submit on their share of its ticks.
    private static func submit(_ encoders: [H264Encoder], results: [StreamResult], frames: [SyntheticFrames], tick: Int,
                               streams: [Stream]? = nil, clock: Int = 1, ticksPerPicture: Int = 1) {
        for index in encoders.indices where streams.map({ isDue($0[index].fps, tick: tick, clock: clock) }) ?? true {
            let buffers = frames[index].buffers
            let now = uptime()
            results[index].willSubmit(at: now)
            let accepted = encoders[index].encode(buffers[(tick / ticksPerPicture + index) % buffers.count], at: now)
            results[index].recordSubmission(accepted: accepted)
        }
    }

    private static func isDue(_ fps: Int, tick: Int, clock: Int) -> Bool {
        tick == 0 || tick * fps / clock != (tick - 1) * fps / clock
    }

    private static func waitForCompletion(_ results: [StreamResult], timeout: TimeInterval = 10) async throws -> Bool {
        let deadline = uptime() + timeout
        while !results.allSatisfy(\.isComplete) {
            guard uptime() < deadline else { return false }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return true
    }

    private static func scenario(name: String, sizes: [(Int, Int)], attempts: Int, paced: Bool, streams: [Stream]? = nil,
                                 content: [SyntheticFrames]? = nil, ticksPerPicture: Int = 1) async throws -> ScenarioResult {
        let frames = try content ?? makeFrames(sizes: sizes)
        let clock = streams?.map(\.fps).max() ?? H264Encoder.frameRate
        func due(_ index: Int, of ticks: Int) -> Int {
            (0..<ticks).filter { isDue(streams?[index].fps ?? clock, tick: $0, clock: clock) }.count
        }
        let results = sizes.map { _ in StreamResult() }
        let encoders: [H264Encoder]
        let setupStarted = uptime()
        do {
            encoders = try makeEncoders(sizes: sizes, results: results, streams: streams)
        } catch {
            return ScenarioResult(success: false, report: ["name": name, "success": false,
                "stage": "encoderSetup", "failure": String(describing: error),
                "sessionCreationMilliseconds": (uptime() - setupStarted) * 1_000,
                "sizes": sizes.map { ["width": $0.0, "height": $0.1] }])
        }
        let setupMilliseconds = (uptime() - setupStarted) * 1_000
        defer { encoders.forEach { $0.invalidate() } }
        var coldStart: [String: Any]?
        var coldStartSucceeded = true
        if paced {
            // Cold native allocation can refuse early frames. Preserve that observation as
            // its own phase; begin the steady-state gate only after all accepted work finishes.
            let coldAttempts = 10
            let coldStarted = uptime()
            for tick in 0..<coldAttempts {
                submit(encoders, results: results, frames: frames, tick: tick, streams: streams, clock: clock, ticksPerPicture: ticksPerPicture)
                let remaining = coldStarted + Double(tick + 1) / Double(clock) - uptime()
                if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
            }
            let coldComplete = try await waitForCompletion(results)
            let coldElapsed = uptime() - coldStarted
            let coldRows = results.enumerated().map { index, result -> [String: Any] in
                let coldAttempts = due(index, of: coldAttempts)
                let count = result.snapshot()
                var row = result.report(elapsed: coldElapsed)
                row["allAttemptsAccepted"] = count.accepted == coldAttempts
                row["success"] = coldComplete && count.attempted == coldAttempts
                    && count.accepted + count.refused == coldAttempts && count.accepted > 0
                    && count.encoded + count.skipped == count.accepted && count.decoded == count.encoded
                    && count.invalid == 0 && count.failures.isEmpty
                return row
            }
            coldStartSucceeded = coldRows.allSatisfy { $0["success"] as? Bool == true }
            coldStart = ["attemptsPerStream": coldAttempts, "elapsedSeconds": coldElapsed,
                         "completionDeadlineMet": coldComplete, "success": coldStartSucceeded,
                         "streams": coldRows]
            guard coldStartSucceeded else {
                return ScenarioResult(success: false, report: ["name": name, "success": false,
                    "stage": "coldStart", "sessionCreationMilliseconds": setupMilliseconds,
                    "coldStart": coldStart!])
            }
        }
        let baseline = results.map { $0.snapshot() }
        let started = uptime()
        for tick in 0..<attempts {
            submit(encoders, results: results, frames: frames, tick: tick, streams: streams, clock: clock, ticksPerPicture: ticksPerPicture)
            if tick == attempts / 2 { encoders.forEach { $0.requestKeyframe() } }
            if paced {
                // Absolute deadlines include submission time rather than quietly lowering the
                // requested rate by sleeping a full frame interval after every submission.
                let remaining = started + Double(tick + 1) / Double(clock) - uptime()
                if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
            }
        }
        let submissionElapsed = uptime() - started
        let complete = try await waitForCompletion(results)
        let elapsed = uptime() - started
        let rows = results.enumerated().map { index, result -> [String: Any] in
            var row = result.report(elapsed: elapsed, since: baseline[index])
            row["width"] = sizes[index].0; row["height"] = sizes[index].1
            let attempts = due(index, of: attempts)
            let count = result.snapshot().since(baseline[index])
            let accounting = count.attempted == attempts && count.accepted + count.refused == attempts
                && count.encoded + count.skipped == count.accepted && count.decoded == count.encoded
                && count.invalid == 0 && count.failures.isEmpty
                && (!paced || count.skipped * 20 <= count.accepted)
            // Above 30 fps a busy Mac can briefly fill both encoder slots. The app resubmits the
            // newest picture when one frees, so a few refusals only cost a refresh.
            let allowedRefusals = clock > H264Encoder.frameRate ? attempts / 20 : 0
            let admission = paced ? count.refused <= allowedRefusals : count.accepted > 0 && count.refused > 0
            row["success"] = complete && accounting && admission
            return row
        }
        let success = coldStartSucceeded && rows.allSatisfy { $0["success"] as? Bool == true }
        var report: [String: Any] = ["name": name, "success": success,
            "paced": paced, "attemptsPerStream": attempts, "streamCount": sizes.count,
            "phase": paced ? "steadyState" : "overload", "sessionCreationMilliseconds": setupMilliseconds,
            "requestedFramesPerSecond": paced ? sizes.indices.map { streams?[$0].fps ?? clock } : [],
            "completionDeadlineMet": complete,
            "submissionElapsedSeconds": submissionElapsed, "elapsedSeconds": elapsed, "streams": rows]
        if let coldStart { report["coldStart"] = coldStart }
        return ScenarioResult(success: success, report: report)
    }

    @MainActor private static func measureDrain(_ encoders: [H264Encoder]) async -> DrainMeasurement {
        let queued = uptime()
        // This probe is queued before synchronous retirement. Its first instruction cannot run
        // on MainActor until all of the native calls below return. An empty baseline separates
        // ordinary executor scheduling overhead from the observed drain duration.
        let probe = Task { @MainActor in (uptime() - queued) * 1_000 }
        let started = uptime()
        var durations: [Double] = []
        for encoder in encoders {
            let before = uptime()
            encoder.invalidate()
            durations.append((uptime() - before) * 1_000)
        }
        let total = (uptime() - started) * 1_000
        return DrainMeasurement(perEncoderMilliseconds: durations, totalMilliseconds: total,
                                mainActorProbeMilliseconds: await probe.value)
    }

    private static func stopRestartMeasurements() async throws -> ScenarioResult {
        let frames = try makeFrames(sizes: sizes)
        var rows: [[String: Any]] = []
        for cycle in 0..<6 {
            // No decoder in the output callback here: this isolates encoder retirement from
            // synthetic receiver work that the production sender callback does not perform.
            let results = sizes.map { _ in StreamResult(decodeEnabled: false) }
            let encoders = try makeEncoders(sizes: sizes, results: results)
            defer { encoders.forEach { $0.invalidate() } }
            submit(encoders, results: results, frames: frames, tick: cycle)
            let warmed = try await waitForCompletion(results)
            let baseline = await measureDrain([])
            for tick in 0..<H264Encoder.maximumInFlightFrames {
                submit(encoders, results: results, frames: frames, tick: cycle + tick + 1)
            }
            let pendingBeforeStop = results.map { result in
                let count = result.snapshot()
                return max(0, count.accepted - count.encoded - count.skipped)
            }
            let measurement = await measureDrain(encoders)
            let afterStop = results.map { $0.snapshot() }
            let rejectsAfterStop = encoders.enumerated().map { index, encoder in
                !encoder.encode(frames[index].buffers[0], at: uptime())
            }
            try await Task.sleep(nanoseconds: 50_000_000)
            let noLateOutput = results.enumerated().allSatisfy { index, result in
                let current = result.snapshot()
                return current.encoded == afterStop[index].encoded && current.failures == afterStop[index].failures
            }
            let validCounts = afterStop.allSatisfy {
                $0.attempted == 1 + H264Encoder.maximumInFlightFrames
                    && $0.accepted + $0.refused == $0.attempted && $0.encoded <= $0.accepted
                    && $0.encoded >= 1 && $0.invalid == 0 && $0.failures.isEmpty
            }
            rows.append(["cycle": cycle + 1, "success": warmed && validCounts && noLateOutput && rejectsAfterStop.allSatisfy { $0 },
                "warmupComplete": warmed, "pendingOutputsBeforeStop": pendingBeforeStop,
                "acceptedWithoutOutputAtStop": afterStop.map { $0.accepted - $0.encoded },
                "rejectedAfterStop": rejectsAfterStop, "noLateOutput": noLateOutput,
                "baselineMainActorProbeMilliseconds": baseline.mainActorProbeMilliseconds,
                "drainMilliseconds": measurement.totalMilliseconds,
                "perEncoderDrainMilliseconds": measurement.perEncoderMilliseconds,
                "mainActorProbeMilliseconds": measurement.mainActorProbeMilliseconds,
                "streams": results.map { $0.report() }])
        }
        let drains = rows.compactMap { $0["drainMilliseconds"] as? Double }
        let probes = rows.compactMap { $0["mainActorProbeMilliseconds"] as? Double }
        let busyCycles = rows.filter { ($0["pendingOutputsBeforeStop"] as? [Int] ?? []).contains { $0 > 0 } }.count
        let success = busyCycles > 0 && rows.allSatisfy { $0["success"] as? Bool == true }
        return ScenarioResult(success: success, report: ["success": success, "cycleCount": rows.count,
            "busyCycles": busyCycles, "maximumDrainMilliseconds": drains.max() ?? 0,
            "maximumMainActorProbeMilliseconds": probes.max() ?? 0,
            "reviewThresholdMilliseconds": 50, "reviewThresholdExceeded": (drains.max() ?? 0) > 50,
            "measurementScope": "Production H264Encoder.invalidate on MainActor with up to two submitted frames per encoder; no ScreenCaptureKit stop or app UI. Pending accepted output may intentionally be suppressed by invalidate.",
            "cycles": rows])
    }
}
