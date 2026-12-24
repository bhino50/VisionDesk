import DeskTransport
import Foundation
import DeskCore

@MainActor
func runVideoDeliveryChecks(_ runner: CheckRunner) async {
    await runEncoderOutputRecoveryChecks(runner)
    await runner.check("Only visible full-size windows use the full rate, and older hosts remain compatible") {
        let screens: Set<UInt32> = [1,2,3,4]
        func rates(_ visible: Set<UInt32>?, remote: Bool = false, quality: DisplayQuality = .sharperText, target: TargetFrameRate = .auto) -> [Int] {
            screens.sorted().map { VideoPacer.requestedRate(id: $0, displays: screens, expanded: visible,
                                                            remote: remote, quality: quality, target: target) }
        }
        runner.expectEqual(rates(nil), [60,60,60,60], "older clients keep all pictures")
        runner.expectEqual(rates([]), [4,4,4,4], "overview tiles")
        runner.expectEqual(rates([2]), [4,90,4,4], "a single expanded display gets the fast cadence")
        runner.expectEqual(rates([1,3]), [60,4,60,4], "two expanded displays")
        runner.expectEqual(rates([1], remote: true), [30,4,4,4], "VPN stays bounded")
        runner.expectEqual(rates([4], quality: .efficient), [4,4,4,60], "a single efficient display runs at 60 Hz")
        runner.expectEqual(rates([1,4], quality: .efficient), [30,4,4,30], "multiple efficient displays stay at 30 Hz")
        runner.expectEqual(rates([1,2,3,4]), [60,60,60,60], "all four remain interactive")
        runner.expectEqual(rates([2], target: .fps120), [4,120,4,4], "a single expanded display honors 120 Hz target")
        runner.expectEqual(rates([1,3], target: .fps120), [90,4,90,4], "two expanded displays cap 120 Hz target at 90 Hz")
    }
    await runner.check("Late window hints cannot strand an actively controlled screen at preview speed") {
        var demand = DisplayDemand()
        let selected: Set<UInt32> = [1, 2, 3, 4]
        runner.expect(!demand.acceptedInput(on: 2, at: 1) && demand.expanded == nil, "an older client stays full rate")
        runner.expect(demand.update([], available: selected), "initial overview")
        runner.expect(demand.acceptedInput(on: 2, at: 2), "accepted input promotes a late screen")
        runner.expect(!demand.acceptedInput(on: 2, at: 4), "a continuous stroke does not reconfigure capture")
        runner.expect(!demand.expire(at: 6) && demand.expanded == [2], "the stroke renews the active rate")
        runner.expect(!demand.update([9], available: selected) && demand.expanded == [2], "unknown hints cannot override it")
        runner.expect(demand.expire(at: 8) && demand.expanded == [], "idle fallback expires")
        runner.expect(demand.update([1], available: selected), "a window opened")
        runner.expect(!demand.acceptedInput(on: 1, at: 10), "a known full-rate screen needs no fallback")
        runner.expect(demand.acceptedInput(on: 2, at: 11) && demand.expanded == [1,2], "preserve an existing screen")
        runner.expect(demand.update([], available: selected) && demand.expanded == [], "explicit close returns to previews immediately")
    }
    await runner.check("Only negotiated decodes release the corresponding screen's video window") {
        var pacer = VideoPacer()
        var other = VideoPacer()
        var timed = VideoPacer()
        timed.sent(1, at: 300)
        timed.sent(2, at: 300.01)
        runner.expect(timed.decoded(2, at: 300.03), "timed receipt")
        runner.expectClose(timed.lastRoundTrip ?? -1, 0.02, "timing belongs to the acknowledged frame", tolerance: 0.00001)
        other.sent(10)
        runner.expectEqual(VideoPacer.window, 6, "pacing window holds six outstanding frames")
        runner.expectEqual(pacer.interval, 0, "no feedback from an older peer does not slow down delivery")
        for sequence: UInt64 in 10...14 { pacer.sent(sequence) }
        runner.expectEqual(pacer.interval, 0, "five outstanding frames stay within the six-frame window")
        pacer.sent(15)
        runner.expectEqual(pacer.interval, 0.02, "six outstanding frames gently pace capture")
        pacer.sent(16)
        runner.expectEqual(pacer.interval, 0.02, "seven outstanding frames keep the first pacing step")
        pacer.sent(17)
        runner.expectEqual(pacer.interval, 0.04, "eight outstanding frames step to 40 ms")
        pacer.sent(18)
        pacer.sent(19)
        runner.expectEqual(pacer.interval, 0.08, "ten outstanding frames step to 80 ms")
        pacer.sent(20)
        pacer.sent(21)
        runner.expectEqual(pacer.interval, 0.25, "twelve outstanding frames drop to sparse 250 ms probes")
        runner.expect(!pacer.decoded(9) && !pacer.decoded(22), "unknown sequence cannot open the window")
        runner.expect(pacer.decoded(20), "one receipt accounts for skipped older receipts")
        runner.expect(!pacer.decoded(20), "a duplicate is harmless")
        runner.expectEqual(pacer.pending, [21], "newer frames remain outstanding")
        runner.expectEqual(other.pending, [10], "other displays have independent windows")
        runner.expectEqual(pacer.interval, 0, "a catch-up restores the original rate")
        for sequence: UInt64 in 22...4000 { pacer.sent(sequence) }
        runner.expectEqual(pacer.pending.count, 16, "a silent client cannot grow memory")
        runner.expectEqual(pacer.interval, 0.25, "a silent client receives only sparse probes")
        runner.expect(pacer.decoded(4000), "a probe can reopen a stalled stream")
        runner.expectEqual(pacer.interval, 0, "recovery neither disconnects nor leaves a delay")
    }
    await runner.check("Capture rate and quality respect the owner's route and display choices") {
        runner.expectEqual(VideoPacer.frameRate(screens: 1, remote: false, quality: .automatic), 90, "one local screen")
        runner.expectEqual(VideoPacer.frameRate(screens: 2, remote: false, quality: .automatic), 60, "two local screens")
        runner.expectEqual(VideoPacer.frameRate(screens: 3, remote: false, quality: .automatic), 60, "three or more local screens")
        runner.expectEqual(VideoPacer.frameRate(screens: 1, remote: true, quality: .automatic), 30, "VPN")
        runner.expectEqual(VideoPacer.frameRate(screens: 1, remote: true, quality: .automatic, target: .fps120), 30, "VPN ignores 120 Hz target")
        runner.expectEqual(VideoPacer.frameRate(screens: 1, remote: false, quality: .efficient), 60, "one efficient screen")
        runner.expectEqual(VideoPacer.frameRate(screens: 2, remote: false, quality: .efficient), 30, "multiple efficient screens")
        runner.expectEqual(VideoPacer.frameRate(screens: 1, remote: false, quality: .efficient, target: .fps120), 60, "efficient ignores 120 Hz target")
        runner.expectEqual(VideoPacer.frameRate(screens: 1, remote: false, quality: .automatic, target: .fps60), 60, "60 Hz target caps one local screen")
        runner.expectEqual(VideoPacer.frameRate(screens: 1, remote: false, quality: .automatic, target: .fps120), 120, "120 Hz target on one local screen")
        runner.expectEqual(VideoPacer.frameRate(screens: 2, remote: false, quality: .automatic, target: .fps120), 90, "120 Hz target on two local screens")
        runner.expectEqual(VideoPacer.frameRate(screens: 3, remote: false, quality: .automatic, target: .fps120), 60, "120 Hz target on three or more local screens")
        let suite = "VisionDesk.FrameChecks." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = CompanionModel(saveDisplayQuality: { CompanionModel.persistDisplayQuality($0, defaults: defaults) })
        runner.expect(model.setDisplayQuality(.efficient), "owner can change picture quality before sharing")
        runner.expectEqual(CompanionModel.loadDisplayQuality(defaults: defaults), .efficient, "choice persists")
        let previous = model.inputCount
        model.receive(DeskMessage(kind: "frameReceipt", displayID: 42, decodedSequence: 100))
        runner.expectEqual(model.inputCount, previous, "a receipt never grants or counts as input")
        runner.expect(!model.controlEnabled, "no access from a receipt")
    }
    func frame(_ sequence: UInt64, keyframe: Bool) -> EncodedVideoFrame {
        EncodedVideoFrame(width: 64, height: 64, sequence: sequence, isKeyframe: keyframe,
            payload: Data([0, 0, 0, 1, keyframe ? 0x65 : 0x41]),
            sps: keyframe ? Data([0x67, 0x42]) : nil, pps: keyframe ? Data([0x68, 0xCE]) : nil)
    }
    await runner.check("Four display queues preserve ordering without starving a recovery keyframe") {
        var delivered: [(UInt32, EncodedVideoFrame)] = []
        var losses = Set<UInt32>()
        let delivery = OrderedVideoDelivery { frames, dropped in delivered += frames; losses.formUnion(dropped) }
        for id: UInt32 in 1...4 {
            delivery.submit(id: id, frame: frame(0, keyframe: true))
            delivery.submit(id: id, frame: frame(1, keyframe: false))
        }
        // An overloaded first display loses its own chain, then immediately offers
        // a recovery keyframe while the other three displays still occupy six slots.
        delivery.submit(id: 1, frame: frame(2, keyframe: false))
        delivery.submit(id: 1, frame: frame(3, keyframe: true))
        await drainMainActor()
        runner.expect(losses.contains(1), "overflow reports the affected display")
        runner.expectEqual(delivered.filter { $0.0 == 1 }.map { $0.1.sequence }, [3], "the recovery keyframe always receives a slot")
        for id: UInt32 in 2...4 {
            runner.expectEqual(delivered.filter { $0.0 == id }.map { $0.1.sequence }, [0, 1], "other display ordering is preserved")
        }
    }
    await runner.check("Unusable encoder output retries a bounded number of times, then yields video") {
        let limit = DisplayCapture.maximumConsecutiveInvalidUnits
        runner.expect(limit >= 2, "a ceiling below two would give up on the first repairable break")
        var budget = InvalidOutputBudget()
        var responses: [InvalidOutputBudget.Response] = []
        for _ in 0..<limit { responses.append(budget.recordInvalid(limit: limit)) }
        runner.expectEqual(responses.dropLast().filter { $0 != .requestKeyframe }.count, 0,
            "every failure below the ceiling asks for a keyframe")
        runner.expect(responses.last == .giveUpOnVideo, "the ceiling stops the retry loop")
        runner.expectEqual(budget.consecutive, limit, "the reported run length is the one that tripped the ceiling")
    }
    await runner.check("One usable frame clears the invalid-output run so corruption cannot accumulate") {
        let limit = DisplayCapture.maximumConsecutiveInvalidUnits
        var budget = InvalidOutputBudget()
        // Alternating failures are intermittent, not terminal: the display keeps its encoder.
        for _ in 0..<(limit * 3) {
            runner.expectEqual(budget.recordInvalid(limit: limit), .requestKeyframe, "an isolated failure is repairable")
            budget.recordValid()
        }
        runner.expectEqual(budget.consecutive, 0, "a usable unit resets the run")
    }
    await runner.check("Image cadence follows actual video delivery, not the presence of an encoder") {
        // The negotiation window: every encoder is live, but the session is still serving JPEG,
        // so that JPEG is the picture the headset sees and must not be cut to the preview rate.
        let negotiating = DisplayCapture.previewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture:true)
        let delivering = DisplayCapture.previewInterval(isDeliveringVideo: true, isHeadsetAttached: true, isVideoCapture:true)
        runner.expect(negotiating < delivering,
            "a live encoder whose video is not being sent must not throttle the image the peer is actually watching")
        runner.expectEqual(negotiating, 1.0 / Double(DisplayCapture.legacyFrameRate),
            "an undelivered-video display runs images at the legacy rate")
    }
    await runner.check("Image fallback runs at the legacy rate, not the preview rate or the capture rate") {
        let streaming = DisplayCapture.previewInterval(isDeliveringVideo: true, isHeadsetAttached: true, isVideoCapture:true)
        let fallback = DisplayCapture.previewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture:true)
        let legacyOnly = DisplayCapture.previewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture:false)
        let legacyInterval = 1.0 / Double(DisplayCapture.legacyFrameRate)
        let captureInterval = 1.0 / Double(DisplayCapture.videoFrameRate)

        runner.expectEqual(streaming, .infinity,
            "while video carries the screen JPEG encoding is paused")
        runner.expectEqual(fallback, legacyInterval,
            "a display that lost video must not stay paused or on the half-second preview cadence")
        runner.expect(fallback < streaming, "falling back resumes JPEG encoding instead of staying paused")
        runner.expect(fallback > captureInterval,
            "falling back must not run at the 30fps capture rate: four displays would be 120 JPEG encodes a second")
        runner.expectEqual(legacyOnly, 0,
            "a capture never configured for video is already paced by ScreenCaptureKit and keeps its exact behavior")

        // The bound that actually matters is the aggregate across every shared display.
        let worstCaseEncodesPerSecond = Double(DeskMessage.maximumSharedDisplays) / fallback
        runner.expect(worstCaseEncodesPerSecond <= Double(DeskMessage.maximumSharedDisplays * DisplayCapture.legacyFrameRate),
            "four displays in fallback stay within the legacy budget of 48 JPEG encodes a second")
    }
    await runner.check("Parameter sets are chosen by NAL type and bounds, not by index") {
        let sps = Data([0x67, 0x42, 0x00, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        func selected(_ candidates: [Data]) -> (Data, Data)? { H264Encoder.parameterSets(among: candidates) }

        let ordered = selected([sps, pps])
        runner.expect(ordered?.0 == sps && ordered?.1 == pps, "the ordinary order is preserved")
        let reversed = selected([pps, sps])
        runner.expect(reversed?.0 == sps && reversed?.1 == pps, "a reversed pair is still read correctly")
        // A supplemental enhancement unit ahead of the real sets is what index 0 and 1 would
        // have mistaken for SPS and PPS.
        let offset = selected([Data([0x06, 0x05]), sps, pps])
        runner.expect(offset?.0 == sps && offset?.1 == pps, "an unrelated leading unit is skipped")
        runner.expect(selected([sps]) == nil, "a missing picture parameter set is refused")
        runner.expect(selected([pps]) == nil, "a missing sequence parameter set is refused")
        runner.expect(selected([]) == nil, "an empty descriptor is refused")
        runner.expect(selected([Data([0xE7, 0x42]), pps]) == nil,
            "forbidden_zero_bit set disqualifies a candidate instead of being masked away")
        runner.expect(selected([Data([0x67]), pps]) == nil, "a one-byte set is below the wire minimum")
        let oversize = Data([0x67]) + Data(repeating: 0, count: EncodedVideoFrame.maximumParameterSetBytes)
        runner.expect(selected([oversize, pps]) == nil, "a set past the wire maximum is refused")
        let firstWins = selected([sps, Data([0x67, 0x4D]), pps])
        runner.expect(firstWins?.0 == sps, "the first usable set of each type is the one chosen")
    }
    await runner.check("Frames skipped after an overflow keep asking for the missing keyframe") {
        var reports = 0
        let delivery = OrderedVideoDelivery { _, losses in reports += losses.count }
        delivery.submit(id: 1, frame: frame(0, keyframe: true))
        delivery.submit(id: 1, frame: frame(1, keyframe: false))
        delivery.submit(id: 1, frame: frame(2, keyframe: false))
        await drainMainActor()
        runner.expectEqual(reports, 1, "the overflow itself is reported")
        delivery.submit(id: 1, frame: frame(3, keyframe: false))
        await drainMainActor()
        runner.expectEqual(reports, 2, "a request the limiter refused can be repeated")
        delivery.submit(id: 1, frame: frame(4, keyframe: true))
        delivery.submit(id: 1, frame: frame(5, keyframe: false))
        await drainMainActor()
        runner.expectEqual(reports, 2, "a restored chain asks for nothing more")
    }
    await runner.check("A refused recovery keyframe is asked for again instead of freezing the screen") {
        let model = CompanionModel(loadLANKey: { PairingKey.generate() }, saveLANKey: { _ in }, saveLANConfiguration: { _ in },
                                   contentProvider: { throw CheckError.preparationAbandoned },
                                   inventory: { [syntheticDisplay(1)] },
                                   liveSession: { HostSessionObservation(onConsole: true, screenLocked: false, displaysAsleep: false) })
        // A link that never started refuses every send, exactly like a full screen queue.
        model.attach(DeskConnection(endpoint: .hostPort(host: "127.0.0.1", port: 1), key: PairingKey.generate()))
        model.peerUsesVideo = true
        model.deliverVideo([(1, frame(1, keyframe: true))], losses: [])
        let first = model.lastKeyframeRequest[1]
        runner.expect(first != nil, "a refused keyframe is asked for again")
        model.deliverVideo([(1, frame(2, keyframe: true))], losses: [])
        try? await Task.sleep(nanoseconds: 550_000_000)
        model.deliverVideo([(1, frame(3, keyframe: false))], losses: [])
        let second = model.lastKeyframeRequest[1] ?? 0
        runner.expect(second > (first ?? 0), "the request repeats once the limiter expires")
        try? await Task.sleep(nanoseconds: 550_000_000)
        model.retryMissingKeyframes()
        runner.expect((model.lastKeyframeRequest[1] ?? 0) > second, "a still screen is asked for without another frame")
        model.stop()
    }
    await runner.check("A dropped predictive chain remains gated across actor drains") {
        var delivered: [EncodedVideoFrame] = []
        let delivery = OrderedVideoDelivery { frames, _ in delivered += frames.map(\.1) }
        delivery.submit(id: 1, frame: frame(0, keyframe: true))
        delivery.submit(id: 1, frame: frame(1, keyframe: false))
        delivery.submit(id: 1, frame: frame(2, keyframe: false))
        await drainMainActor()
        runner.expect(delivered.isEmpty, "overflow sheds the orphaned chain")
        delivery.submit(id: 1, frame: frame(3, keyframe: false))
        await drainMainActor()
        runner.expect(delivered.isEmpty, "a later drain cannot admit orphaned predicted frames")
        delivery.submit(id: 1, frame: frame(4, keyframe: true))
        await drainMainActor()
        runner.expectEqual(delivered.map(\.sequence), [4], "a new keyframe restores delivery")
    }
    await runner.check("HiDPI and rotated displays scale capture sizing by backing pixel width") {
        runner.expectEqual(
            DisplayCapture.backingPixelWidth(logicalWidth: 1920, modeWidth: 1920, modePixelWidth: 1920, fallback: 0),
            1920, "1x display keeps logical width"
        )
        let mbpPixels = DisplayCapture.backingPixelWidth(logicalWidth: 2056, modeWidth: 2056, modePixelWidth: 4112, fallback: 2056)
        runner.expectEqual(mbpPixels, 4112, "2x HiDPI MacBook Pro reports backing pixel width, not points")
        let sharpMBP = try DisplayCapture.dimensions(pixelWidth: mbpPixels, displayWidth: 2056, displayHeight: 1329, video: true, quality: .sharp)
        runner.expectEqual(sharpMBP.width, 2560, "sharp profile uses full 2560px ceiling on HiDPI displays")
        runner.expectEqual(
            DisplayCapture.backingPixelWidth(logicalWidth: 1920, modeWidth: 1920, modePixelWidth: 3840, fallback: 1920),
            3840, "4K scaled to 1080p HiDPI reports 3840px"
        )
        runner.expectEqual(
            DisplayCapture.backingPixelWidth(logicalWidth: 1080, modeWidth: 1920, modePixelWidth: 3840, fallback: 1080),
            2160, "rotated 4K portrait with unrotated mode preserves portrait backing width"
        )
        runner.expectEqual(
            DisplayCapture.backingPixelWidth(logicalWidth: 1080, modeWidth: 1080, modePixelWidth: 2160, fallback: 1080),
            2160, "rotated 4K portrait with rotated mode preserves portrait backing width"
        )
        runner.expectEqual(
            DisplayCapture.backingPixelWidth(logicalWidth: 1440, modeWidth: 0, modePixelWidth: 2880, fallback: 1440),
            1440, "zero mode width falls back safely"
        )
        runner.expectEqual(
            DisplayCapture.backingPixelWidth(logicalWidth: 1440, modeWidth: 1440, modePixelWidth: 0, fallback: 1440),
            1440, "zero mode pixel width falls back safely"
        )
        runner.expectEqual(
            DisplayCapture.backingPixelWidth(logicalWidth: 0, modeWidth: 1440, modePixelWidth: 2880, fallback: 1440),
            1440, "zero logical width falls back safely"
        )
    }
    await runner.check("Effective JPEG pacing avoids double-throttling a 12 fps stream") {
        let legacyRate = DisplayCapture.legacyFrameRate
        let legacyInterval = 1.0 / Double(legacyRate)
        let preview = DisplayCapture.previewOnlyInterval
        runner.expectEqual(
            DisplayCapture.effectivePreviewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture: true, configuredRate: legacyRate),
            0, "12 fps fallback stream already paced by ScreenCaptureKit is not double-throttled"
        )
        runner.expectEqual(
            DisplayCapture.effectivePreviewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture: true, configuredRate: 4),
            0, "4 fps stream warming up on attach emits immediately"
        )
        runner.expectEqual(
            DisplayCapture.effectivePreviewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture: true, configuredRate: 30),
            legacyInterval, "30 fps stream before rate downgrade stays capped at legacy cadence"
        )
        runner.expectEqual(
            DisplayCapture.effectivePreviewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture: true, configuredRate: 60),
            legacyInterval, "60 fps stream before rate downgrade stays capped at legacy cadence"
        )
        runner.expectEqual(
            DisplayCapture.effectivePreviewInterval(isDeliveringVideo: false, isHeadsetAttached: false, isVideoCapture: true, configuredRate: 4),
            preview, "unattached host keeps preview cadence"
        )
        runner.expectEqual(
            DisplayCapture.effectivePreviewInterval(isDeliveringVideo: true, isHeadsetAttached: true, isVideoCapture: true, configuredRate: 4),
            .infinity, "active video delivery pauses JPEG encoding"
        )
        runner.expectEqual(
            DisplayCapture.effectivePreviewInterval(isDeliveringVideo: false, isHeadsetAttached: true, isVideoCapture: false, configuredRate: legacyRate),
            0, "legacy-only capture stays unthrottled when watched"
        )
    }
}
