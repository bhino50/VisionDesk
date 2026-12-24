import AppKit
import ScreenCaptureKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import DeskCore

final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Paces genuine idle callbacks; their actual cadence still depends on ScreenCaptureKit.
    static let idleRepeatInterval: TimeInterval = 0.8
    /// While no headset is attached, cache a JPEG for the next attach at two per second, and
    /// pace the warm-up H.264 encoder the same way when no headset is receiving video.
    static let previewOnlyInterval: TimeInterval = 0.5
    static let jpegQuality = 0.76
    static let videoFrameRate = 30
    static let legacyFrameRate = 12
    static let maximumWidth = 1_920
    /// Holding one buffer back for the idle repeat has to leave the stream room to keep
    /// filling, so the video path asks for a deeper queue than the JPEG-only path. The JPEG
    /// output holds at most one frame, and only while pacing has one pending.
    static let videoQueueDepth = 6
    static let legacyQueueDepth = 3
    /// How many consecutive unusable access units are tolerated before video is given up on.
    ///
    /// Every unusable unit costs a forced keyframe, which is the most expensive output the
    /// encoder produces. If the defect belongs to the session rather than to one frame, that
    /// retry never succeeds, so an unbounded count would spend the whole capture budget emitting
    /// IDRs that are discarded — while the display stays blank. At 30fps this ceiling spends
    /// roughly a quarter second on recovery before falling back to JPEG.
    static let maximumConsecutiveInvalidUnits = 8

    let id: UInt32
    private let queue = DispatchQueue(label: "VisionDesk.capture", qos: .userInteractive)
    /// The JPEG output: pacing, the newest frame it held back, and the idle repeat. Touched only
    /// from the serial capture queue.
    private let preview: PreviewPipeline
    private let onEncodedFrame: (@Sendable (UInt32, EncodedVideoFrame) -> Void)?
    private let onFailure: @Sendable (CaptureFailure) -> Void
    /// Reports that H.264 is no longer available for this display while capture itself is still
    /// healthy. A caller that supplies this degrades to JPEG instead of restarting capture;
    /// without it the failure is reported through `onFailure` exactly as before.
    private let onVideoUnavailable: (@Sendable (String) -> Void)?
    private var stream: SCStream?

    // Touched only from the serial capture queue. Monotonic: a backward wall-clock step must not
    // stall idle repeats for a static screen.
    private var lastVideoSubmission = -Double.infinity
    private lazy var idleRepeater = CaptureIdleRepeater(queue: queue, interval: Self.idleRepeatInterval) { [weak self] in
        self?.repeatIdleFrame(at: ProcessInfo.processInfo.systemUptime)
    }

    // Shared between the capture queue, the encoder's output handler and the main actor.
    private let lock = NSLock()
    private var encoder: H264Encoder?
    private var encoderFailed = false
    /// Latched once no further video may be produced or rebuilt for this display, by its own
    /// encoder failing or by the session giving up on video globally. Checked in `emit` so an
    /// access unit already in the encoder's pipeline at that moment is discarded rather than
    /// arriving after the client has been told to expect images.
    private var videoDisabled = false
    /// Whether the session is actually putting this display's H.264 on the wire. A live encoder
    /// is not the same thing: during negotiation every encoder runs while the peer is still
    /// being served JPEG, and throttling on encoder existence would cut the picture the headset
    /// is really watching to two frames a second for the whole of that window.
    private var isDeliveringVideo = false
    /// With no headset attached, only the reconnect cache needs JPEG updates.
    private var isHeadsetAttached = false
    private var isStopped = false
    private var streamStopRequested = false
    private var sequence: UInt64 = 0
    private var invalidOutput = InvalidOutputBudget()
    /// The most recent genuinely captured frame, re-encoded as H.264 while the desktop sits idle.
    /// It is never synthesized. Repeats stop on an observed suspension or capture teardown.
    /// Kept only while video can still use it; the JPEG output holds its own pending frame.
    private var latestPixelBuffer: CVPixelBuffer?

    /// True only while a hardware H.264 session is actually running. Nothing may advertise the
    /// codec on the strength of the callback alone.
    var isEncodingVideo: Bool {
        lock.lock()
        defer { lock.unlock() }
        return encoder != nil
    }

    /// Computes backing pixel width from the active display mode's scale factor so Retina and
    /// rotated displays are not capped at 1× logical points (`CGDisplayPixelsWide` returns points).
    static func backingPixelWidth(logicalWidth: Int, modeWidth: Int, modePixelWidth: Int, fallback: Int) -> Int {
        guard logicalWidth > 0, modeWidth > 0, modePixelWidth > 0 else { return fallback }
        let scaled = (Double(logicalWidth) * Double(modePixelWidth) / Double(modeWidth)).rounded()
        guard scaled.isFinite, scaled >= 1, scaled < Double(Int32.max) else { return fallback }
        return Int(scaled)
    }

    static func backingPixelWidth(for displayID: CGDirectDisplayID, logicalWidth: Int) -> Int {
        let fallback = CGDisplayPixelsWide(displayID)
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return fallback }
        return backingPixelWidth(logicalWidth: logicalWidth, modeWidth: mode.width,
                                 modePixelWidth: mode.pixelWidth, fallback: fallback)
    }

    /// The decoder limits height and total pixels as well as width. A rotated
    /// ultrawide monitor can exceed the pixel budget even at 1,920 pixels wide.
    static func dimensions(pixelWidth: Int, displayWidth: Int, displayHeight: Int, video: Bool,
                           quality: DisplayQuality.Profile = .efficient) throws -> (width: Int, height: Int) {
        do {
            let size = try DisplayCaptureSize(pixelWidth: pixelWidth, aspectWidth: displayWidth,
                                              aspectHeight: displayHeight, format: video ? .h264 : .jpeg,
                                              quality: quality)
            return (size.width, size.height)
        } catch {
            throw CaptureFailure(retryable: "Waiting for the selected screen to report a supported size.")
        }
    }

    private let frameRate: Int
    private let maximumFrameRate: Int
    private let remote: Bool
    private let captureWidth: Int
    private let captureHeight: Int
    // Confined to the output queue. Keep one configuration update in flight
    // and collapse all intermediate window changes into the current request.
    private var presentationRate: Int
    private var configuredRate: Int
    private var updatingRate = false
    private let quality: DisplayQuality.Profile
    // The lock protects the feedback window. Pending work and deadlines belong
    // to the serial capture queue. No extra pixel buffers are retained.
    private var pacer = VideoPacer()
    private var hasPendingVideo = false
    private var retryScheduled = false

    func sent(_ sequence: UInt64) {
        lock.lock()
        pacer.sent(sequence)
        lock.unlock()
    }

    func decoded(_ sequence: UInt64) -> TimeInterval? {
        lock.lock()
        let wasLimited = pacer.interval > 0
        let accepted = pacer.decoded(sequence)
        let elapsed = accepted ? pacer.lastRoundTrip : nil
        let resume = wasLimited && accepted && pacer.interval == 0
        lock.unlock()
        if resume { queue.async { [weak self] in self?.retryLatest() } }
        return elapsed
    }

    init(display: SCDisplay, quality: DisplayQuality.Profile = .efficient,
         frameRate: Int = DisplayCapture.videoFrameRate, maximumFrameRate: Int? = nil,
         remote: Bool = false,
         onFrame: @escaping @Sendable (UInt32, Data?) -> Void,
         onEncodedFrame: (@Sendable (UInt32, EncodedVideoFrame) -> Void)? = nil,
         onVideoUnavailable: (@Sendable (String) -> Void)? = nil,
         onFailure: @escaping @Sendable (CaptureFailure) -> Void) throws {
        let size = try Self.dimensions(pixelWidth: Self.backingPixelWidth(for: display.displayID, logicalWidth: display.width),
                                       displayWidth: display.width, displayHeight: display.height,
                                       video: onEncodedFrame != nil, quality: quality)
        self.captureWidth = size.width
        self.captureHeight = size.height
        self.frameRate = frameRate
        self.maximumFrameRate = max(frameRate, maximumFrameRate ?? frameRate)
        self.remote = remote
        self.presentationRate = frameRate
        self.configuredRate = onEncodedFrame == nil ? Self.legacyFrameRate : frameRate
        self.quality = quality
        self.id = display.displayID
        self.preview = PreviewPipeline(id: display.displayID, invalidate: { onFrame($0, nil) }, deliver: onFrame)
        self.onEncodedFrame = onEncodedFrame
        self.onVideoUnavailable = onVideoUnavailable
        self.onFailure = onFailure
        super.init()
        stream = SCStream(filter: SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []),
                          configuration: configuration(rate: configuredRate), delegate: self)
    }

    private func configuration(rate: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = captureWidth
        config.height = captureHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(rate))
        config.queueDepth = onEncodedFrame == nil ? Self.legacyQueueDepth : Self.videoQueueDepth
        config.showsCursor = true
        if onEncodedFrame != nil {
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            // Match the encoder's BT.709 VUI colorimetry and sRGB primaries so ScreenCaptureKit
            // does not emit default BT.601 / native-gamut frames that decode shifted on Vision Pro.
            config.colorSpaceName = CGColorSpace.sRGB
            config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        } else {
            config.pixelFormat = kCVPixelFormatType_32BGRA
        }
        config.capturesAudio = false
        return config
    }

    func setPresentationRate(_ rate: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            let previous = self.presentationRate
            self.presentationRate = min(self.maximumFrameRate, max(4, rate))
            self.updateSourceRate()
            if self.presentationRate > previous { self.retryLatest() }
        }
    }

    private func updateSourceRate() {
        guard !updatingRate, let stream else { return }
        lock.lock()
        let stopped = isStopped
        let rate = !isHeadsetAttached ? 4 : isDeliveringVideo ? presentationRate : Self.legacyFrameRate
        lock.unlock()
        guard !stopped, rate != configuredRate else { return }
        updatingRate = true
        stream.updateConfiguration(configuration(rate: rate)) { [weak self] error in
            let applied = error == nil
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.updatingRate = false
                if applied { self.configuredRate = rate }
                // A rejected rate leaves the original source usable. Only
                // retry for changed demand, never loop on an unsupported rate.
                self.lock.lock()
                let desired = !self.isHeadsetAttached ? 4 : self.isDeliveringVideo ? self.presentationRate : Self.legacyFrameRate
                self.lock.unlock()
                if desired != rate { self.updateSourceRate() }
            }
        }
    }

    private func hasStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    func start() async throws {
        guard let stream, !hasStopped() else { return }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        do {
            try await stream.startCapture()
        } catch {
            try? stream.removeStreamOutput(self, type: .screen)
            throw error
        }
        if hasStopped() {
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(self, type: .screen)
            return
        }
        queue.async { [self] in
            if !hasStopped() { idleRepeater.start() }
        }
    }

    /// Stops capture and tears down the encoder. After this returns, no further encoded frame
    /// can be produced for this display, including from a late ScreenCaptureKit callback.
    func stop() async {
        requestStop()
        guard beginStreamStop(), let stream else { return }
        try? await stream.stopCapture()
        try? stream.removeStreamOutput(self, type: .screen)
    }

    private func beginStreamStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let first = !streamStopRequested
        streamStopRequested = true
        return first
    }

    /// Revokes all output immediately, before waiting for any display's native teardown, and
    /// tears the encoder down synchronously so no lock is held across a suspension point.
    /// `stop()` performs the asynchronous ScreenCaptureKit retirement afterward.
    func requestStop() {
        lock.lock()
        guard !isStopped else { lock.unlock(); return }
        isStopped = true
        let stale = encoder
        encoder = nil
        latestPixelBuffer = nil
        lock.unlock()
        stale?.invalidate()
        // A frame held back by pacing goes back to ScreenCaptureKit's pool. This runs after any
        // callback already in flight, and every later callback sees the stop latch.
        queue.async { [self] in idleRepeater.stop(); preview.discardPending() }
    }

    /// Thread-safe. Asks the encoder to emit the next frame as a keyframe so a client that has
    /// just attached, or has just lost the reference chain, can resynchronize.
    func requestKeyframe() {
        lock.lock()
        let encoder = self.encoder
        lock.unlock()
        // With no session yet, the first frame of the next session is a keyframe anyway.
        encoder?.requestKeyframe()
        // An unchanged screen can go silent. A new viewer or a receiver
        // recovering a lost reference should not have to wait for the idle timer.
        queue.async { [weak self] in self?.retryLatest(forceKeyframe: true) }
    }

    private struct PreviewSnapshot: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    /// Thread-safe. Records whether the session is currently sending this display's compressed
    /// video to the peer, which is what decides the JPEG cadence. Called from the main actor as
    /// the session negotiates, promotes to video, or falls back to images.
    func setDeliveringVideo(_ delivering: Bool) {
        lock.lock()
        let wasStreaming = isDeliveringVideo && isHeadsetAttached && onEncodedFrame != nil
        isDeliveringVideo = delivering && !videoDisabled
        if !isDeliveringVideo { pacer = VideoPacer() }
        let nowStreaming = isDeliveringVideo && isHeadsetAttached && onEncodedFrame != nil
        let snapshot = wasStreaming && !nowStreaming && !isStopped
            ? latestPixelBuffer.map { PreviewSnapshot(buffer: $0) }
            : nil
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.updateSourceRate()
            if let snapshot { self.flushPreviewSnapshot(snapshot.buffer) }
        }
    }

    /// Thread-safe. Records whether a headset session is attached at all, which decides whether
    /// the JPEG is anyone's picture or only the companion's preview. Called from the main actor.
    func setHeadsetAttached(_ attached: Bool) {
        lock.lock()
        let wasStreaming = isDeliveringVideo && isHeadsetAttached && onEncodedFrame != nil
        isHeadsetAttached = attached
        pacer = VideoPacer()
        let nowStreaming = isDeliveringVideo && isHeadsetAttached && onEncodedFrame != nil
        let snapshot = wasStreaming && !nowStreaming && !isStopped
            ? latestPixelBuffer.map { PreviewSnapshot(buffer: $0) }
            : nil
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            if !attached { self.presentationRate = self.frameRate }
            self.updateSourceRate()
            if let snapshot { self.flushPreviewSnapshot(snapshot.buffer) }
        }
    }

    /// Encodes a fresh fallback JPEG immediately when leaving active video delivery (detach or
    /// image fallback), using the newest retained buffer while the capture source is still live.
    private func flushPreviewSnapshot(_ fallback: CVPixelBuffer) {
        guard idleRepeater.sourceAvailable, !hasStopped(), currentPreviewInterval().isFinite else { return }
        lock.lock()
        let buffer = latestPixelBuffer ?? fallback
        lock.unlock()
        preview.frame(buffer, at: ProcessInfo.processInfo.systemUptime, interval: 0)
    }

    /// Gives up on H.264 for this display without reporting anything.
    ///
    /// Used when the session falls back to images because *another* display's encoder failed. A
    /// healthy capture left encoding would keep throttling its JPEG to the two-per-second
    /// preview cadence while that JPEG is the only picture the headset still receives, so every
    /// capture has to be latched off together. Silent by design: the caller already knows why,
    /// and notifying back would let one failure fan out into another round of fallbacks.
    func disableVideo() {
        lock.lock()
        guard !videoDisabled else {
            lock.unlock()
            return
        }
        videoDisabled = true
        isDeliveringVideo = false
        let stale = encoder
        encoder = nil
        latestPixelBuffer = nil
        lock.unlock()
        // Tearing a session down runs its pending output handlers, so it never happens inline:
        // this can be called from the main actor while a VideoToolbox callback is in flight.
        queue.async { stale?.invalidate() }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let stopped = isStopped
        latestPixelBuffer = nil
        lock.unlock()
        guard !stopped else { return }
        queue.async { [self] in idleRepeater.sourceAvailable = false; preview.discardPending() }
        onFailure(CaptureFailure(error))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return }
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        guard !stopped else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let frameStatus = SCFrameStatus(rawValue: raw)
        // ScreenCaptureKit may stay silent on an unchanged desktop. The independent repeat
        // clock keeps that active stream visible without requiring another idle callback.
        // A blank/suspended/stopped observation revokes repeats until a real frame returns.
        if frameStatus == .idle {
            repeatIdleFrame(at: now)
            return
        }
        guard frameStatus == .complete || frameStatus == .started,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            idleRepeater.sourceAvailable = false
            hasPendingVideo = false
            preview.discardPending()
            lock.lock(); latestPixelBuffer = nil; lock.unlock()
            return
        }
        idleRepeater.sourceAvailable = true
        retainForIdleRepeat(pixelBuffer)
        submitVideo(pixelBuffer, at: now)
        preview.frame(pixelBuffer, at: now, interval: currentPreviewInterval())
    }

    // MARK: Video

    private func submitVideo(_ pixelBuffer: CVPixelBuffer, at uptime: TimeInterval, forceKeyframe: Bool = false) {
        guard onEncodedFrame != nil else { return }
        lock.lock()
        let disabled = isStopped || videoDisabled
        let previewLimit: TimeInterval = presentationRate == 4 ? 0.25 : 0
        let interval = isHeadsetAttached && isDeliveringVideo ? max(previewLimit, pacer.interval) : Self.previewOnlyInterval
        lock.unlock()
        guard !disabled else { return }
        let delay = interval - (uptime - lastVideoSubmission)
        if !forceKeyframe, delay > 0 {
            scheduleLatest(after: delay)
            return
        }
        hasPendingVideo = false
        guard let encoder = activeEncoder(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)) else { return }
        if encoder.encode(pixelBuffer, at: uptime) {
            lastVideoSubmission = uptime
        } else {
            // Saturation can hit the final frame of a scroll. Deliver it as
            // soon as a slot opens, even if the desktop has stopped moving.
            scheduleLatest(after: min(0.008, 1.0 / Double(max(1, presentationRate))))
        }
    }

    /// The skipped frame may have been the last change before the screen went still.
    private func resubmitSkippedFrame() {
        scheduleLatest(after: 1.0 / Double(max(1, presentationRate)))
    }

    private func scheduleLatest(after delay: TimeInterval) {
        hasPendingVideo = true
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + max(delay, 0.001)) { [weak self] in
            self?.retryScheduled = false
            self?.retryLatest()
        }
    }

    private func retryLatest(forceKeyframe: Bool = false) {
        guard (forceKeyframe || hasPendingVideo), idleRepeater.sourceAvailable else { return }
        lock.lock()
        let buffer = isStopped || videoDisabled || (forceKeyframe && !isHeadsetAttached) ? nil : latestPixelBuffer
        lock.unlock()
        guard let buffer else { return }
        submitVideo(buffer, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: forceKeyframe)
    }

    /// Returns the session for these dimensions, building one if the geometry changed. Called
    /// only from the serial capture queue, so creation never races with itself; the lock is
    /// there for `stop()` and `requestKeyframe()`.
    private func activeEncoder(width: Int, height: Int) -> H264Encoder? {
        lock.lock()
        if isStopped || encoderFailed || videoDisabled {
            lock.unlock()
            return nil
        }
        if let encoder, encoder.width == width, encoder.height == height {
            lock.unlock()
            return encoder
        }
        let stale = encoder
        encoder = nil
        lock.unlock()

        // Never hold the lock across these: tearing a session down runs its pending output
        // handlers, and those take the same lock.
        stale?.invalidate()
        do {
            let created = try H264Encoder(
                width: width, height: height, quality: quality, framesPerSecond: maximumFrameRate,
                remote: remote,
                onEncoded: { [weak self] unit in self?.emit(unit) },
                onFailure: { [weak self] reason in self?.reportEncoderFailure(reason) },
                onKeyframeNeeded: { [weak self] in self?.requestKeyframe() },
                onSlotAvailable: { [weak self] in self?.queue.async { [weak self] in self?.retryLatest() } },
                onFrameSkipped: { [weak self] in self?.queue.async { [weak self] in self?.resubmitSkippedFrame() } }
            )
            lock.lock()
            guard !isStopped, !encoderFailed, !videoDisabled else {
                lock.unlock()
                created.invalidate()
                return nil
            }
            encoder = created
            lock.unlock()
            return created
        } catch {
            reportEncoderFailure("Hardware H.264 encoding is unavailable: \(error).")
            return nil
        }
    }

    /// Called from the encoder's output handler, so this runs on a VideoToolbox callback thread
    /// and must never re-enter VideoToolbox. A unit that cannot be represented on the wire is
    /// answered with a keyframe request, but only while the run of failures stays bounded: past
    /// the ceiling the session is given up on so the JPEG path can take the display back.
    private func emit(_ unit: H264Encoder.EncodedUnit) {
        guard let onEncodedFrame else { return }
        lock.lock()
        guard !isStopped, !videoDisabled else {
            lock.unlock()
            return
        }
        let candidate = EncodedVideoFrame(
            width: unit.width, height: unit.height, sequence: sequence &+ 1,
            isKeyframe: unit.isKeyframe, payload: unit.payload, sps: unit.sps, pps: unit.pps
        )
        guard candidate.isValid else {
            let response = invalidOutput.recordInvalid(limit: Self.maximumConsecutiveInvalidUnits)
            // Read under the lock: another callback thread may record a failure the moment
            // this one releases it, and the message must name the run that actually tripped.
            let count = invalidOutput.consecutive
            lock.unlock()
            switch response {
            case .requestKeyframe:
                // Dropping an access unit breaks the chain the next predicted frame assumes,
                // and consuming no sequence number keeps the wire dense for whatever follows.
                requestKeyframe()
            case .giveUpOnVideo:
                // Asking for yet another keyframe would only buy another unusable unit.
                reportEncoderFailure("The hardware H.264 encoder produced \(count) unusable frames in a row. Falling back to image updates for this display.")
            }
            return
        }
        invalidOutput.recordValid()
        sequence = candidate.sequence
        lock.unlock()
        onEncodedFrame(id, candidate)
    }

    /// Latches the failure so the companion stops paying for retries, and lets the JPEG path
    /// return to full rate rather than leaving the client on a two-frame-per-second preview.
    ///
    /// Safe to call from any thread, including a VideoToolbox output handler: the state is
    /// latched synchronously, so no further frame is submitted, but tearing the session down
    /// runs its pending handlers and is therefore deferred to the capture queue rather than
    /// re-entering VideoToolbox from inside its own callback.
    private func reportEncoderFailure(_ reason: String) {
        lock.lock()
        let alreadyFailed = encoderFailed
        encoderFailed = true
        videoDisabled = true
        isDeliveringVideo = false
        pacer = VideoPacer()
        let stale = encoder
        encoder = nil
        // The last JPEG can predate the video. Show the newest picture once in its place, then
        // return the surface to the pool because no H.264 idle repeat can use it any more.
        let snapshot = latestPixelBuffer.map { PreviewSnapshot(buffer: $0) }
        latestPixelBuffer = nil
        let stopped = isStopped
        lock.unlock()
        guard !alreadyFailed, !stopped else {
            queue.async { [weak self] in
                stale?.invalidate()
                self?.updateSourceRate()
            }
            return
        }
        let degrade = onVideoUnavailable
        let fail = onFailure
        queue.async { [weak self] in
            stale?.invalidate()
            self?.updateSourceRate()
            if let snapshot { self?.flushPreviewSnapshot(snapshot.buffer) }
            if let degrade { degrade(reason) } else { fail(CaptureFailure(retryable: reason)) }
        }
    }

    /// Keeps the newest frame for the H.264 idle repeat, and only while video can still use it.
    /// Once video is given up — this display's encoder failed, or the session fell back for every
    /// display — a buffer kept here would only pin a ScreenCaptureKit surface. The JPEG output
    /// keeps its own pending frame (`PreviewPipeline`), so JPEG-only captures are covered too.
    private func retainForIdleRepeat(_ pixelBuffer: CVPixelBuffer) {
        guard onEncodedFrame != nil else { return }
        lock.lock()
        if !isStopped && !videoDisabled { latestPixelBuffer = pixelBuffer }
        lock.unlock()
    }

    private func repeatIdleFrame(at uptime: TimeInterval) {
        lock.lock(); let stopped = isStopped; lock.unlock()
        guard !stopped, idleRepeater.sourceAvailable else { return }
        preview.idle(at: uptime, interval: currentPreviewInterval())
        guard onEncodedFrame != nil, uptime - lastVideoSubmission >= Self.idleRepeatInterval else { return }
        lock.lock()
        let buffer = isStopped ? nil : latestPixelBuffer
        lock.unlock()
        guard let buffer else { return }
        submitVideo(buffer, at: uptime)
    }

    // MARK: JPEG preview

    /// The minimum spacing between JPEG frames.
    ///
    /// The deciding fact is whether the headset is actually watching the JPEG. With no headset
    /// attached nobody is: the JPEG only refreshes the copy sent on the next attach,
    /// so it is paced as a preview. That is the state an unattended
    /// host spends most of its time in, and pacing it as the headset's picture cost four
    /// displays 48 full-size JPEG encodes a second for an audience of none.
    ///
    /// With a headset attached, the deciding fact is whether compressed video is actually
    /// reaching it, not whether an encoder exists. Those differ for the whole negotiation
    /// window — every encoder is live while the session is still serving JPEG — and they differ
    /// again when one display's encoder fails and the session falls back for all of them.
    ///
    /// While video is being delivered JPEG encoding is paused (`.infinity`) to avoid continuous
    /// GPU stalls; leaving active video delivery immediately encodes the latest retained buffer.
    /// Otherwise JPEG is the picture the headset sees and has to run at a usable rate — but not
    /// the capture rate: a video-configured stream delivers 60fps+, which across four displays
    /// would spend far more CPU and bandwidth than the legacy path ever did for 12fps.
    ///
    /// A capture that was never configured for video is already paced at `legacyFrameRate` by
    /// ScreenCaptureKit itself, so while a headset watches it keeps its unthrottled behavior
    /// exactly: imposing the same interval on a 12fps stream would drop frames on float-boundary
    /// jitter and halve the rate.
    static func previewInterval(isDeliveringVideo: Bool, isHeadsetAttached: Bool, isVideoCapture: Bool) -> TimeInterval {
        guard isHeadsetAttached else { return previewOnlyInterval }
        guard isVideoCapture else { return 0 }
        return isDeliveringVideo ? .infinity : 1.0 / Double(legacyFrameRate)
    }

    /// The JPEG every image path sends, or nil when it cannot be encoded or would not fit on the
    /// wire. Static so its cost can be measured on a synthetic frame without capturing a screen.
    static func encodeJPEG(_ pixelBuffer: CVPixelBuffer, context: CIContext) -> Data? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        // `DeskMessage.isValid` refuses anything larger. A frame past it would be cached, then
        // fail on every send and on every idle repeat, so it is refused here instead.
        guard CGImageDestinationFinalize(destination), data.length <= DeskMessage.maximumJPEGBytes else { return nil }
        return data as Data
    }

    /// Effective JPEG spacing for a stream currently configured at `configuredRate`. Once
    /// ScreenCaptureKit itself paces a watched negotiating or fallback stream at or below
    /// `legacyFrameRate`, applying the same interval again drops early frames on timer jitter.
    static func effectivePreviewInterval(isDeliveringVideo: Bool, isHeadsetAttached: Bool,
                                         isVideoCapture: Bool, configuredRate: Int) -> TimeInterval {
        if isHeadsetAttached, !isDeliveringVideo, configuredRate <= legacyFrameRate { return 0 }
        return previewInterval(isDeliveringVideo: isDeliveringVideo, isHeadsetAttached: isHeadsetAttached,
                               isVideoCapture: isVideoCapture)
    }

    /// This display's JPEG spacing right now; see `previewInterval` and `effectivePreviewInterval`.
    private func currentPreviewInterval() -> TimeInterval {
        lock.lock()
        let delivering = isDeliveringVideo
        let attached = isHeadsetAttached
        lock.unlock()
        return Self.effectivePreviewInterval(isDeliveringVideo: delivering, isHeadsetAttached: attached,
                                             isVideoCapture: onEncodedFrame != nil,
                                             configuredRate: configuredRate)
    }
}

/// A capture-queue clock independent of ScreenCaptureKit's change-driven callbacks.
/// An unchanged active stream may repeat its last genuine frame; suspension and stop revoke it.
/// All methods and properties are confined to the supplied serial queue.
final class CaptureIdleRepeater: @unchecked Sendable {
    var sourceAvailable = false
    private let queue: DispatchQueue
    private let interval: TimeInterval
    private let repeatFrame: @Sendable () -> Void
    private var timer: DispatchSourceTimer?

    init(queue: DispatchQueue, interval: TimeInterval, repeatFrame: @escaping @Sendable () -> Void) {
        self.queue = queue; self.interval = interval; self.repeatFrame = repeatFrame
    }

    func start() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, self.sourceAvailable else { return }
            self.repeatFrame()
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        sourceAvailable = false
        timer?.cancel(); timer = nil
    }

    deinit { timer?.cancel() }
}

/// A display's JPEG output: pacing, the newest frame pacing held back, and the idle repeat.
///
/// Pacing used to drop every frame inside its interval for good, and an idle callback only
/// re-sent the last JPEG. So a change that came less than an interval after the previous image —
/// a keystroke, the cursor coming to rest, a clock tick — and was followed by a still screen was
/// never encoded: the copy sent on the next attach and a headset
/// watching images all kept the older picture until the screen changed again. Now the newest
/// held-back frame is kept and encoded at the first idle callback after the interval, in place
/// of the repeat. That holds on every path that carries JPEG: no headset attached, a JPEG-only
/// headset, a session that fell back from video, and a capture never configured for video.
///
/// A frame that fails to encode is not retried, so a screen that cannot be encoded costs one
/// attempt rather than one per idle callback. At most one frame is held, only while it is
/// pending, and it is released once it is encoded, superseded or discarded.
///
/// Confined to its capture's serial queue. Nothing here touches ScreenCaptureKit, so the
/// behavior harness drives exactly this code with synthetic frames and explicit times.
final class PreviewPipeline: @unchecked Sendable {
    let id: UInt32
    private let encode: (CVPixelBuffer) -> Data?
    private let deliver: @Sendable (UInt32, Data) -> Void
    private let invalidate: @Sendable (UInt32) -> Void
    /// The last JPEG handed on, repeated while the desktop sits idle.
    private(set) var latestJPEG: Data?
    /// When the last JPEG was handed on, fresh or repeated. Monotonic uptime: a backward
    /// wall-clock step must not stall idle repeats for a static screen.
    private var lastDelivery = -Double.infinity
    /// The newest captured frame the interval held back, not yet encoded.
    private var pending: CVPixelBuffer?

    var hasPendingFrame: Bool { pending != nil }

    init(id: UInt32, encode: @escaping (CVPixelBuffer) -> Data? = PreviewPipeline.productionEncoder(),
         invalidate: @escaping @Sendable (UInt32) -> Void = { _ in },
         deliver: @escaping @Sendable (UInt32, Data) -> Void) {
        self.id = id
        self.encode = encode
        self.invalidate = invalidate
        self.deliver = deliver
    }

    /// The production JPEG settings on a Core Image context of the pipeline's own.
    static func productionEncoder() -> (CVPixelBuffer) -> Data? {
        let context = CIContext(options: [.cacheIntermediates: false])
        return { DisplayCapture.encodeJPEG($0, context: context) }
    }

    /// A captured frame: encoded now once `interval` has passed since the last image, otherwise
    /// held back in place of any older pending frame.
    func frame(_ buffer: CVPixelBuffer, at uptime: TimeInterval, interval: TimeInterval) {
        guard !interval.isInfinite else { pending = nil; return }
        guard uptime - lastDelivery >= interval else {
            pending = buffer
            return
        }
        // Newer than anything held back, whether or not it encodes.
        pending = nil
        send(buffer, at: uptime)
    }

    /// An idle callback: capture is alive and the desktop has not changed since the last frame.
    /// A held-back frame is encoded once the interval allows; otherwise the last JPEG is repeated
    /// on the idle cadence, which keeps the headset's freshness window satisfied.
    func idle(at uptime: TimeInterval, interval: TimeInterval) {
        guard !interval.isInfinite else { pending = nil; return }
        if let held = pending {
            guard uptime - lastDelivery >= interval else { return }
            pending = nil
            send(held, at: uptime)
        } else if let latestJPEG, uptime - lastDelivery >= DisplayCapture.idleRepeatInterval {
            lastDelivery = uptime
            deliver(id, latestJPEG)
        }
    }

    /// A blank or suspended display must not replay its old pixels on attach.
    func discardPending() {
        pending = nil
        if latestJPEG != nil {
            latestJPEG = nil
            invalidate(id)
        }
    }

    private func send(_ buffer: CVPixelBuffer, at uptime: TimeInterval) {
        // An unencodable change means the previous JPEG no longer represents
        // this screen. Repeating it would falsely keep remote input enabled.
        // Keep the cadence on failure so a bad frame cannot defeat pacing.
        lastDelivery = uptime
        guard let jpeg = encode(buffer) else { discardPending(); return }
        latestJPEG = jpeg
        deliver(id, jpeg)
    }
}

/// More displays are connected than one session carries. No start can succeed until the
/// arrangement changes, so this is never retried.
struct DisplayLimitExceeded: LocalizedError, Equatable {
    let count: Int

    var errorDescription: String? {
        "This prototype supports up to four displays. Disconnect extra displays before sharing."
    }

    /// What an unattended remote host reports while it waits for a shareable arrangement.
    static let remoteStatus = "This prototype supports up to four displays. Disconnect extra displays; remote sharing resumes on its own once four or fewer are connected."
}

/// Why capture ended, and whether the companion may start it again on its own.
///
/// An unattended host used to retry every capture stop. Three outcomes are not worth retrying.
/// A stop from the macOS screen-sharing controls is the owner's own choice, and restarting
/// capture seconds later would override it. A refused recording permission or missing
/// entitlement cannot succeed until the owner changes System Settings, so retrying only repeats
/// the refusal every 30 seconds indefinitely. More displays than a session carries cannot be
/// shared until one is disconnected; retrying that held the Mac awake indefinitely while nothing
/// was shared. ScreenCaptureKit codes are matched together with their domain, and every other
/// error keeps the previous retry behavior.
struct CaptureFailure: LocalizedError, Equatable, Sendable {
    var errorDescription: String? { reason }
    enum Disposition: Equatable, Sendable {
        /// An interruption that can clear up: a display going away, the system stopping the
        /// stream, a dropped connection to the capture service, an encoder failure.
        case retry
        /// Someone stopped sharing from the macOS screen-sharing controls (`userStopped`).
        case stoppedByOwner
        /// macOS refused capture (`userDeclined`) or this build lacks the entitlement.
        case notPermitted
        /// More displays are connected than a session carries (`DisplayLimitExceeded`).
        case unsupportedArrangement
        /// The source cannot fit a safe capture surface without changing its aspect ratio.
        case invalidGeometry
    }

    let disposition: Disposition
    let reason: String

    init(_ error: Error) {
        let nsError = error as NSError
        if error is DisplayLimitExceeded {
            disposition = .unsupportedArrangement
        } else if let geometry = error as? DisplayCaptureSize.Failure, geometry == .unrepresentableAspectRatio {
            disposition = .invalidGeometry
        } else {
            disposition = Self.disposition(domain: nsError.domain, code: nsError.code)
        }
        reason = nsError.localizedDescription
    }

    init(retryable reason: String) {
        disposition = .retry
        self.reason = reason
    }

    static func disposition(domain: String, code: Int) -> Disposition {
        guard domain == SCStreamErrorDomain else { return .retry }
        switch code {
        case SCStreamError.Code.userStopped.rawValue:
            return .stoppedByOwner
        case SCStreamError.Code.userDeclined.rawValue, SCStreamError.Code.missingEntitlements.rawValue:
            return .notPermitted
        default:
            return .retry
        }
    }
}

/// Bounded recovery from encoder output that cannot be put on the wire.
///
/// A single unusable access unit is ordinary — the reference chain broke, and a fresh keyframe
/// repairs it. An unbroken run of them is not: it means the defect belongs to the session, and
/// each retry produces another equally expensive IDR that is also discarded. Counting only
/// consecutive failures is what separates the two, so intermittent corruption never accumulates
/// into a false give-up.
struct InvalidOutputBudget {
    enum Response: Equatable {
        case requestKeyframe
        case giveUpOnVideo
    }

    private(set) var consecutive = 0

    mutating func recordValid() { consecutive = 0 }

    mutating func recordInvalid(limit: Int) -> Response {
        consecutive += 1
        return consecutive >= limit ? .giveUpOnVideo : .requestKeyframe
    }
}

/// One queued delivery and one latest image per capture, regardless of main-thread load.
final class LatestFrameDelivery: @unchecked Sendable {
    private let lock = NSLock()
    // A nil image invalidates the reconnect cache in the same mailbox order.
    private var latest: (UInt32, Data?)?
    private var scheduled = false
    private let deliver: @MainActor @Sendable (UInt32, Data?) -> Void

    init(deliver: @escaping @MainActor @Sendable (UInt32, Data?) -> Void) { self.deliver = deliver }

    func submit(id: UInt32, jpeg: Data?) {
        lock.lock()
        latest = (id, jpeg)
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        if needsSchedule {
            Task { @MainActor [self] in
                if let value = take() { deliver(value.0, value.1) }
            }
        }
    }

    private func take() -> (UInt32, Data?)? {
        lock.lock(); defer { lock.unlock() }
        let value = latest
        latest = nil; scheduled = false
        return value
    }
}
