import AVFoundation
import Combine
import DeskCore
import Foundation
import ImageIO
import UIKit
import VideoToolbox

private struct DecodedDeskFrame: @unchecked Sendable {
    let image: CGImage
}

private enum DeskFrameDecoder {
    // Limit both the wire payload and decoded pixels before allocating a bitmap.
    static func decode(_ data: Data) -> DecodedDeskFrame? {
        guard !data.isEmpty, data.count <= DeskMessage.maximumJPEGBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), type as String == "public.jpeg",
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0,
              width.doubleValue <= 8_192, height.doubleValue <= 8_192,
              width.doubleValue * height.doubleValue <= 8_500_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return DecodedDeskFrame(image: image)
    }
}

/// Process-wide admission, acquired before creating a task. A video decoder retains its
/// lease between frames, so even synchronous destruction cannot escape the native-work cap.
/// There are no suspended waiters or queued acquisition requests: saturation drops work.
private final class NativeDecodeSlot {
    static let capacity = 4
    private static let lock = NSLock()
    private static var count = 0
    let queue = DispatchQueue(label: "VisionDesk.decode", qos: .userInitiated)
    var decoder: H264Decoder?

    static func acquire() -> NativeDecodeSlot? {
        lock.lock(); defer { lock.unlock() }
        guard count < capacity else { return nil }
        count += 1
        return NativeDecodeSlot()
    }

    static func run<Result: Sendable>(on queue: DispatchQueue,
                                      _ work: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private static func releaseCount() {
        lock.lock()
        count -= 1
        lock.unlock()
    }

    private init() {}

    deinit {
        // Retire before returning capacity, including when an idle stream is removed,
        // without running VTDecompressionSessionInvalidate synchronously on @MainActor.
        if let decoder {
            let queue = self.queue
            queue.async {
                decoder.invalidate()
                Self.releaseCount()
            }
        } else {
            Self.releaseCount()
        }
    }
}

/// Thread-safe fan-out for attached `AVSampleBufferDisplayLayer`s so decoded `CVPixelBuffer`s
/// are enqueued directly from the decode queue without bouncing through `@MainActor`.
/// Serializing `enqueue` and `flush` under the same lock as the epoch prevents a stale in-flight
/// frame from landing after a reset, resize, or source switch flushes the layer.
private final class VideoLayerSink: @unchecked Sendable {
    private struct WeakLayer {
        weak var layer: AVSampleBufferDisplayLayer?
        weak var renderer: AVSampleBufferVideoRenderer?
    }

    enum EnqueueResult: Sendable {
        case enqueued
        case noLayers
        case stale
    }

    struct AttachResult: Sendable {
        let becameActive: Bool
        let replayedLastFrame: Bool
    }

    private let lock = NSLock()
    private var layers: [WeakLayer] = []
    private var thumbnailConsumers = 0
    private var epoch: UUID
    private var awaitingDecodedKeyframe = false
    private var lastSampleBuffer: CMSampleBuffer?

    init(epoch: UUID) {
        self.epoch = epoch
    }

    /// Returns whether the live layer count transitioned from 0 to 1 and whether a
    /// retained sample buffer was immediately enqueued onto the newly attached layer.
    /// Captures `sampleBufferRenderer` on `@MainActor` (where `CALayer` is isolated) so
    /// background enqueues and flushes never touch the `@MainActor`-isolated layer property.
    @MainActor
    @discardableResult
    func attach(_ layer: AVSampleBufferDisplayLayer) -> AttachResult {
        let renderer = layer.sampleBufferRenderer
        lock.lock(); defer { lock.unlock() }
        pruneLocked()
        let wasEmpty = layers.isEmpty
        let isNew = !layers.contains(where: { $0.layer === layer })
        if isNew {
            layers.append(WeakLayer(layer: layer, renderer: renderer))
            if let last = lastSampleBuffer {
                if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                    renderer.flush()
                }
                renderer.enqueue(last)
                let succeeded = renderer.status != .failed
                if !succeeded { renderer.flush() }
                return AttachResult(becameActive: wasEmpty, replayedLastFrame: succeeded)
            }
        }
        return AttachResult(becameActive: wasEmpty && !layers.isEmpty, replayedLastFrame: false)
    }

    @MainActor
    func detach(_ layer: AVSampleBufferDisplayLayer) {
        lock.lock(); defer { lock.unlock() }
        layers.removeAll { $0.layer == nil || $0.renderer == nil || $0.layer === layer }
    }

    var hasLayers: Bool {
        lock.lock(); defer { lock.unlock() }
        pruneLocked()
        return !layers.isEmpty
    }

    func setEpoch(_ epoch: UUID) {
        lock.lock()
        self.epoch = epoch
        lock.unlock()
    }

    func setAwaitingDecodedKeyframe(_ awaiting: Bool) {
        lock.lock()
        awaitingDecodedKeyframe = awaiting
        lock.unlock()
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer, epoch: UUID, isKeyframe: Bool) -> EnqueueResult {
        lock.lock(); defer { lock.unlock() }
        guard self.epoch == epoch, !awaitingDecodedKeyframe || isKeyframe else { return .stale }
        pruneLocked()
        let targets: [(AVSampleBufferDisplayLayer, AVSampleBufferVideoRenderer)] = layers.compactMap { entry in
            guard let layer = entry.layer, let renderer = entry.renderer else { return nil }
            return (layer, renderer)
        }
        guard !targets.isEmpty else { return .noLayers }
        var anySucceeded = false
        for (_, renderer) in targets {
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
            }
            renderer.enqueue(sampleBuffer)
            if renderer.status == .failed {
                renderer.flush()
            } else {
                anySucceeded = true
            }
        }
        guard anySucceeded else {
            lastSampleBuffer = nil
            return .noLayers
        }
        lastSampleBuffer = sampleBuffer
        return .enqueued
    }

    func flush(removingDisplayedImage: Bool) {
        lock.lock(); defer { lock.unlock() }
        if removingDisplayedImage {
            lastSampleBuffer = nil
        }
        pruneLocked()
        for entry in layers {
            guard entry.layer != nil, let renderer = entry.renderer else { continue }
            renderer.flush(removingDisplayedImage: removingDisplayedImage, completionHandler: nil)
        }
    }

    /// Returns `true` when thumbnail demand transitioned from 0 to 1.
    @discardableResult
    func beginThumbnail() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let wasZero = thumbnailConsumers == 0
        thumbnailConsumers += 1
        return wasZero
    }

    func endThumbnail() {
        lock.lock(); defer { lock.unlock() }
        thumbnailConsumers = max(0, thumbnailConsumers - 1)
    }

    var needsThumbnail: Bool {
        lock.lock(); defer { lock.unlock() }
        return thumbnailConsumers > 0
    }

    private func pruneLocked() {
        layers.removeAll { $0.layer == nil || $0.renderer == nil }
    }
}

private enum LiveVideoResult: @unchecked Sendable {
    case enqueued(size: CGSize, thumbnail: CGImage?, thumbnailAt: TimeInterval?)
    case fallbackImage(CGImage)
    case discarded
    case failed
    case budgetExceeded
}

@MainActor
final class DisplayStream: ObservableObject, Identifiable {
    /// Decoding a backlog only shows the user the past. The queue stays short, and overflowing
    /// it resynchronizes on the next keyframe instead of catching up through stale pictures.
    ///
    /// Overflow also cancels the current pinch and any queued typing, so it has to mean a decoder
    /// that fell behind, never an ordinary network stall. The Mac keeps sending until its receipt
    /// window fills (`VideoPacer.window`) and then only probes, so everything it sends during a
    /// quarter-second stall at 90 fps fits here and drains in a few milliseconds per frame.
    static let maximumPendingVideoFrames = 10
    static let freshnessInterval: TimeInterval = 2.5
    static let maximumNativeWorkers = NativeDecodeSlot.capacity
    private nonisolated static let thumbnailInterval: TimeInterval = 0.25

    let id: UInt32
    private(set) var inputGeneration: UInt64 = 0
    func invalidateInput() { inputGeneration &+= 1 }
    @Published private(set) var info: DisplayInfo
    @Published private(set) var image: UIImage?
    @Published private(set) var frameSize: CGSize?
    @Published private(set) var hasLiveVideoLayerFrame = false
    @Published private(set) var receivedAt: TimeInterval?
    @Published private(set) var decodeWarning: String?

    var hasVisiblePicture: Bool { image != nil || hasLiveVideoLayerFrame }

    /// True while nothing further can be decoded until the Mac emits a keyframe. It starts
    /// true because a stream that has never seen a keyframe has nothing to predict from.
    private(set) var needsKeyframe = true
    /// True after a video gap, malformed unit, decode failure, or clear until a keyframe
    /// actually finishes decoding. Prevents an in-flight pre-gap frame from re-enabling input
    /// once a recovery keyframe is merely queued.
    private var awaitingDecodedKeyframe = false {
        didSet { sink.setAwaitingDecodedKeyframe(awaitingDecodedKeyframe) }
    }
    private var videoBudgetExceeded = false
    // Read at 1 Hz only while details are open. These counters never invalidate a view.
    private var windowStart: TimeInterval?
    private var windowFrames = 0
    private(set) var decodedFPS: Double?
    private(set) var lastDecodeMS: Double?

    private func recordFrame(arrivedAt: TimeInterval, at stamp: TimeInterval) {
        lastDecodeMS = max(0, stamp - arrivedAt) * 1_000
        if let start = windowStart, stamp >= start {
            windowFrames += 1
            if stamp - start >= 1 {
                decodedFPS = Double(windowFrames) / (stamp - start)
                windowStart = stamp
                windowFrames = 0
            }
        } else {
            windowStart = stamp
            windowFrames = 0
            decodedFPS = nil
        }
    }

    private func clearRates() {
        windowStart = nil
        windowFrames = 0
        decodedFPS = nil
        lastDecodeMS = nil
    }

    /// Set by the client model. Fires whenever the stream newly needs a keyframe; it can fire
    /// repeatedly, so the caller is expected to rate-limit the request it sends.
    var onKeyframeNeeded: (@MainActor () -> Void)?
    var onInputInvalidated: (@MainActor () -> Void)?
    var onDecodedVideo: (@MainActor (UInt64) -> Void)?

    /// Which source last published for this display. Readable so a test can state which
    /// pipeline a transition handed the stream to; only `switchSource` changes it.
    private(set) var usesVideo = false
    private struct PendingFrame<Payload: Sendable>: Sendable {
        let payload: Payload
        let arrivedAt: TimeInterval
    }

    private var latestJPEG: PendingFrame<Data>?
    private var workerTask: Task<Void, Never>?
    private var decoderNeedsRetirement = false
    private var activeDecoderFormat: H264Decoder.PixelFormat = .bgra
    private var pendingNativeUpgrade = false
    private var lastThumbnailAt: TimeInterval?
    private let now: () -> TimeInterval
    private let beforeNativeWork: @Sendable (String) -> Void
    private let makeDecoder: (() -> H264Decoder)?
    private let usesDefaultDecoder: Bool
    private let sink: VideoLayerSink
    private var epoch: UUID

    private var pendingVideo: [PendingFrame<EncodedVideoFrame>] = []
    private var sequencer = VideoStreamSequencer()
    private var nativeSlot: NativeDecodeSlot?

    init(info: DisplayInfo, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         beforeNativeWork: @escaping @Sendable (String) -> Void = { _ in },
         makeDecoder: (() -> H264Decoder)? = nil) {
        let initialEpoch = UUID()
        self.now = now
        self.beforeNativeWork = beforeNativeWork
        self.makeDecoder = makeDecoder
        self.usesDefaultDecoder = makeDecoder == nil
        self.epoch = initialEpoch
        self.sink = VideoLayerSink(epoch: initialEpoch)
        self.id = info.id
        self.info = info
    }

    var imageSize: CGSize {
        frameSize ?? image?.size ?? CGSize(width: CGFloat(info.width), height: CGFloat(info.height))
    }

    func attachVideoLayer(_ layer: AVSampleBufferDisplayLayer) {
        let result = sink.attach(layer)
        if result.replayedLastFrame, usesVideo, !hasLiveVideoLayerFrame {
            hasLiveVideoLayerFrame = true
        }
        guard result.becameActive, usesDefaultDecoder, usesVideo,
              nativeSlot?.decoder != nil, !decoderNeedsRetirement,
              activeDecoderFormat != .native else { return }
        // Keep displaying BGRA IOSurfaces seamlessly until the requested keyframe lands, then
        // retire and rebuild in `.native` (NV12) right before decoding that keyframe.
        pendingNativeUpgrade = true
        if !videoBudgetExceeded { onKeyframeNeeded?() }
    }

    func detachVideoLayer(_ layer: AVSampleBufferDisplayLayer) {
        sink.detach(layer)
        guard !sink.hasLayers else { return }
        pendingNativeUpgrade = false
        if hasLiveVideoLayerFrame { hasLiveVideoLayerFrame = false }
    }

    func beginThumbnail() {
        if sink.beginThumbnail() { lastThumbnailAt = nil }
    }

    func endThumbnail() {
        sink.endThumbnail()
    }

    func update(info: DisplayInfo) {
        // Point size can change without the pixel grid moving, and the cached bitmap is still
        // correct in that case.
        let resized = info.width != self.info.width || info.height != self.info.height
        self.info = info
        guard resized else { return }
        // The cached frame has the old aspect ratio, so `isFresh()` would vouch for an image
        // that maps taps to the wrong place. Drop it and cancel any in-flight decode of a
        // pre-resize frame; the next frame restores the screen.
        clear()
    }

    func isFresh(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard hasVisiblePicture, let receivedAt,
              !usesVideo || (!sequencer.isAwaitingKeyframe && !awaitingDecodedKeyframe) else { return false }
        return uptime - receivedAt < Self.freshnessInterval
    }

    /// Recover an individually stalled screen without reconnecting the other displays.
    /// Requesting recovery does not make its old picture fresh or enable input.
    func requestRefreshIfStalled(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard usesVideo, !videoBudgetExceeded, !isFresh(at: uptime) else { return }
        onKeyframeNeeded?()
    }

    func accept(jpeg: Data) {
        guard jpeg.count <= DeskMessage.maximumJPEGBytes, jpeg.starts(with: [0xff, 0xd8, 0xff]) else {
            // Refused before the source changes: a payload this stream cannot use is not a
            // transition, and tearing a working video pipeline down over it would be worse
            // than the frame being dropped.
            decodeWarning = "The Mac sent an unsupported frame."
            return
        }
        switchSource(toVideo: false)
        // While a frame decodes, keep only the newest replacement for this display.
        latestJPEG = PendingFrame(payload: jpeg, arrivedAt: now())
        startWorkerIfNeeded()
    }

    /// Admits one compressed access unit. Unlike a JPEG, a predicted frame is meaningless on
    /// its own, so the sequencer decides what may reach the decoder at all and the picture is
    /// only published once a decode actually succeeds.
    func accept(video frame: EncodedVideoFrame) {
        // Validated before the source changes, for the same reason an unusable JPEG is: a
        // payload this stream cannot use is not a transition. Switching first would let a
        // single malformed video message cancel a JPEG decode mid-flight and — because
        // `isFresh()` only consults the sequencer while the stream is on video — revoke a
        // still picture's freshness, disabling control on a screen that images are serving
        // perfectly well.
        guard frame.isValid else {
            decodeWarning = "The Mac sent an unsupported frame."
            // Only a stream already on video has a reference chain to resynchronize. A
            // malformed unit may still have advanced the sender's chain, so that stream has
            // to wait for a keyframe and give up its freshness meanwhile. A stream being
            // served by images has neither a chain nor anything to wait for.
            if usesVideo {
                sequencer.requireKeyframe()
                requireKeyframe()
            }
            return
        }
        switchSource(toVideo: true)
        let hadVideoGeometry = sequencer.width != nil
        let wasAwaitingKeyframe = awaitingDecodedKeyframe || sequencer.isAwaitingKeyframe
        let matchesDisplayedSize = (frameSize ?? image?.size) == CGSize(width: frame.width, height: frame.height)
        switch sequencer.admit(frame) {
        case .decode(let resetsPipeline):
            // A geometry change invalidates the decoder, the queued frames behind it and the
            // picture already on screen, all of which describe the previous screen size.
            // Keep a matching-size initial cached JPEG on the first keyframe so connect does
            // not flash blank before the first H.264 frame decodes.
            if resetsPipeline {
                if !hadVideoGeometry, matchesDisplayedSize {
                    if awaitingDecodedKeyframe { resetPipelines(keepLastPicture: true) }
                } else {
                    resetPipelines()
                }
            } else if frame.isKeyframe, wasAwaitingKeyframe {
                // Discard any in-flight pre-gap decode so it cannot publish ahead of this keyframe.
                advanceEpoch()
                receivedAt = nil
            }
            enqueue(frame)
        case .rejectMalformed:
            // Unreachable from here now that validity is checked above and `admit` applies
            // the same predicate. Kept so the policy's own answer is still honoured if
            // either check ever moves: keep the last picture for context, and disable
            // control until a valid keyframe restores the reference chain.
            decodeWarning = "The Mac sent an unsupported frame."
            requireKeyframe(requestFromPeer: !videoBudgetExceeded)
        case .rejectStale:
            return
        case .rejectGap, .rejectAwaitingKeyframe:
            // Frames already queued are still a continuous chain and stay queued; only this
            // one is unusable.
            requireKeyframe(requestFromPeer: !videoBudgetExceeded)
        }
    }

    func clear() {
        resetPipelines()
        sequencer.reset()
        videoBudgetExceeded = false
        decodeWarning = nil
        requireKeyframe()
    }

    // MARK: Source transitions

    /// Hands the stream from one source to the other.
    ///
    /// Both directions happen inside one live session. The Mac sends a cached JPEG for every
    /// display the moment a client attaches and only moves to H.264 once it has the client's
    /// codec, and a display whose hardware encoder fails latches back to JPEG for good. So a
    /// decode belonging to the source being retired can still be in flight here, and without
    /// invalidation its older picture would land on top of the newer source's and refresh the
    /// freshness stamp while doing it. Bumping the epoch makes that result unpublishable.
    ///
    /// The picture already on screen stays: it is the newest frame this stream actually
    /// accepted, and blanking it would disable control for a frame on every single connect.
    private func switchSource(toVideo: Bool) {
        guard usesVideo != toVideo else { return }
        usesVideo = toVideo
        clearRates()
        invalidateInFlightWork()
        guard !toVideo else { return }
        // Leaving video retires the decoder, so a later return to video cannot predict from
        // state the sender no longer shares. The sequence numbering is deliberately kept: the
        // Mac's fallback disables video on the capture objects it already has rather than
        // rebuilding them, so their counters keep climbing and a return to video resumes
        // above the recorded number. `requireKeyframe` is therefore right where `reset` would
        // be wrong. The requirement is recorded rather than announced, too: a Mac that just
        // gave up on its encoder has no keyframe to send, so asking for one is pure noise.
        if hasLiveVideoLayerFrame { hasLiveVideoLayerFrame = false }
        lastThumbnailAt = nil
        sink.flush(removingDisplayedImage: true)
        retireDecoder()
        sequencer.requireKeyframe()
        videoBudgetExceeded = false
        needsKeyframe = true
    }

    // MARK: Video pipeline

    private func enqueue(_ frame: EncodedVideoFrame) {
        // A keyframe is self-contained and supersedes any queued frames behind a slow decode,
        // so it must never trigger overflow and discard itself.
        if frame.isKeyframe { pendingVideo.removeAll(keepingCapacity: true) }
        pendingVideo.append(PendingFrame(payload: frame, arrivedAt: now()))
        guard pendingVideo.count <= Self.maximumPendingVideoFrames else {
            // The decoder is not keeping up. Shedding the backlog costs one keyframe and
            // returns the user to live, where draining it would only add latency.
            resetPipelines(keepLastPicture: true)
            sequencer.requireKeyframe()
            requireKeyframe()
            return
        }
        startWorkerIfNeeded()
    }

    /// One retained worker owns all native work, including retirement, across every epoch.
    /// Reset clears bounded pending state but cannot abandon a synchronous native operation.
    /// A new source therefore waits for the old operation and its retirement to finish.
    private func startWorkerIfNeeded() {
        guard workerTask == nil else { return }
        if nativeSlot == nil {
            guard let acquired = NativeDecodeSlot.acquire() else {
                latestJPEG = nil
                pendingVideo.removeAll()
                if usesVideo {
                    sequencer.requireKeyframe()
                    requireKeyframe()
                }
                return
            }
            nativeSlot = acquired
        }
        workerTask = Task { @MainActor [weak self] in
            while let self {
                guard let queue = self.nativeSlot?.queue else {
                    self.workerTask = nil
                    return
                }
                let hook = self.beforeNativeWork
                if self.decoderNeedsRetirement {
                    self.decoderNeedsRetirement = false
                    let old = self.nativeSlot?.decoder
                    self.nativeSlot?.decoder = nil
                    self.activeDecoderFormat = .bgra
                    if let old {
                        await NativeDecodeSlot.run(on: queue) {
                            hook("retire")
                            old.invalidate()
                        }
                    }
                    continue
                }
                let currentEpoch = self.epoch
                if let pending = self.latestJPEG {
                    self.latestJPEG = nil
                    let decoded = await NativeDecodeSlot.run(on: queue) {
                        hook("jpeg")
                        return DeskFrameDecoder.decode(pending.payload)
                    }
                    guard self.epoch == currentEpoch else { continue }
                    self.publish(decoded, arrivedAt: pending.arrivedAt)
                } else if let first = self.pendingVideo.first {
                    if first.payload.isKeyframe, self.pendingNativeUpgrade, self.usesDefaultDecoder,
                       self.sink.hasLayers, self.nativeSlot?.decoder != nil, self.activeDecoderFormat != .native {
                        self.pendingNativeUpgrade = false
                        self.decoderNeedsRetirement = true
                        // Reset the video layer pipeline before switching from BGRA to NV12 while
                        // preserving the displayed frame until the upgrade keyframe renders.
                        self.sink.flush(removingDisplayedImage: false)
                        continue
                    }
                    let next = self.pendingVideo.removeFirst()
                    await self.runVideoStep(next: next, queue: queue, epoch: currentEpoch, hook: hook)
                } else {
                    // Keep video reference state under its lease. JPEG-only work has
                    // no native state left, so another display may use the capacity now.
                    if self.nativeSlot?.decoder == nil { self.nativeSlot = nil }
                    self.workerTask = nil
                    return
                }
            }
        }
    }

    private func runVideoStep(next: PendingFrame<EncodedVideoFrame>, queue: DispatchQueue,
                              epoch currentEpoch: UUID, hook: @escaping @Sendable (String) -> Void) async {
        let sink = self.sink
        if sink.hasLayers {
            guard !awaitingDecodedKeyframe || next.payload.isKeyframe else { return }
            let decoder = activeDecoder()
            let thumbnailNow = now()
            let lastThumbnailAt = self.lastThumbnailAt
            let needsInitialThumbnail = image == nil
            let result: LiveVideoResult = await NativeDecodeSlot.run(on: queue) {
                hook("video")
                switch decoder.decodePixelBuffer(next.payload) {
                case .failed:
                    return .failed
                case .budgetExceeded:
                    return .budgetExceeded
                case .pixelBuffer(let decoded):
                    guard let sampleBuffer = H264Decoder.makeDisplaySampleBuffer(from: decoded.pixelBuffer) else {
                        decoder.reset()
                        return .failed
                    }
                    switch sink.enqueue(sampleBuffer, epoch: currentEpoch, isKeyframe: next.payload.isKeyframe) {
                    case .stale:
                        return .discarded
                    case .noLayers:
                        guard let image = Self.makeCGImage(from: decoded.pixelBuffer,
                                                           expectedWidth: decoded.width,
                                                           expectedHeight: decoded.height) else {
                            decoder.reset()
                            return .failed
                        }
                        return .fallbackImage(image)
                    case .enqueued:
                        let due = needsInitialThumbnail || lastThumbnailAt.map { thumbnailNow - $0 >= Self.thumbnailInterval } ?? true
                        let thumbnail = (sink.needsThumbnail && due)
                            ? Self.makeCGImage(from: decoded.pixelBuffer,
                                               expectedWidth: decoded.width,
                                               expectedHeight: decoded.height)
                            : nil
                        let size = CGSize(width: decoded.width, height: decoded.height)
                        return .enqueued(size: size, thumbnail: thumbnail, thumbnailAt: thumbnail != nil ? thumbnailNow : nil)
                    }
                }
            }
            guard epoch == currentEpoch else { return }
            switch result {
            case .failed:
                handleVideoFailure(budgetExceeded: false)
            case .budgetExceeded:
                handleVideoFailure(budgetExceeded: true)
            case .discarded:
                return
            case .fallbackImage(let image):
                finishDecodedVideoImage(image, frame: next)
            case .enqueued(let size, let thumbnail, let thumbnailAt):
                guard !awaitingDecodedKeyframe || next.payload.isKeyframe else { return }
                videoBudgetExceeded = false
                let stamp = now()
                receivedAt = next.arrivedAt
                recordFrame(arrivedAt: next.arrivedAt, at: stamp)
                if frameSize != size { frameSize = size }
                if sink.hasLayers, !hasLiveVideoLayerFrame { hasLiveVideoLayerFrame = true }
                if let thumbnail {
                    image = UIImage(cgImage: thumbnail)
                    self.lastThumbnailAt = thumbnailAt ?? stamp
                }
                if decodeWarning != nil { decodeWarning = nil }
                completeVideoFrame(next.payload)
            }
            return
        }

        let decoder = activeDecoder()
        let outcome = await NativeDecodeSlot.run(on: queue) {
            hook("video")
            return decoder.decodeWithOutcome(next.payload)
        }
        guard epoch == currentEpoch else { return }
        switch outcome {
        case .failed:
            handleVideoFailure(budgetExceeded: false)
        case .budgetExceeded:
            handleVideoFailure(budgetExceeded: true)
        case .image(let image):
            finishDecodedVideoImage(image, frame: next)
        }
    }

    private func handleVideoFailure(budgetExceeded: Bool) {
        resetPipelines(keepLastPicture: true)
        sequencer.requireKeyframe()
        if budgetExceeded {
            videoBudgetExceeded = true
            decodeWarning = "Video budget exceeded — try Efficient quality or close a screen."
            requireKeyframe(requestFromPeer: false)
        } else {
            decodeWarning = "A frame could not be displayed."
            requireKeyframe()
        }
    }

    private func finishDecodedVideoImage(_ image: CGImage, frame next: PendingFrame<EncodedVideoFrame>) {
        // Ignore a pre-gap predicted frame that completed while waiting for a keyframe.
        guard !awaitingDecodedKeyframe || next.payload.isKeyframe else { return }
        videoBudgetExceeded = false
        publish(DecodedDeskFrame(image: image), arrivedAt: next.arrivedAt)
        // This newer CGImage supersedes any sample buffer retained before the layer detached.
        if hasLiveVideoLayerFrame { hasLiveVideoLayerFrame = false }
        sink.flush(removingDisplayedImage: true)
        completeVideoFrame(next.payload)
    }

    private func completeVideoFrame(_ payload: EncodedVideoFrame) {
        if payload.isKeyframe, !sequencer.isAwaitingKeyframe {
            awaitingDecodedKeyframe = false
        }
        needsKeyframe = sequencer.isAwaitingKeyframe || awaitingDecodedKeyframe
        if !needsKeyframe { onDecodedVideo?(payload.sequence) }
    }

    private nonisolated static func makeCGImage(from pixelBuffer: CVPixelBuffer,
                                                expectedWidth: Int, expectedHeight: Int) -> CGImage? {
        var created: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &created) == noErr,
              let image = created,
              image.width == expectedWidth, image.height == expectedHeight else { return nil }
        return image
    }

    private func publish(_ decoded: DecodedDeskFrame?, arrivedAt: TimeInterval) {
        if let decoded {
            let stamp = now()
            let wasExpiredJPEG = !usesVideo && image != nil && !isFresh(at: stamp)
            let newImage = UIImage(cgImage: decoded.image)
            let newSize = newImage.size
            image = newImage
            if frameSize != newSize { frameSize = newSize }
            // Decoding an old packet must not make its pixels safe to interact with again.
            receivedAt = arrivedAt
            recordFrame(arrivedAt: arrivedAt, at: stamp)
            if wasExpiredJPEG, isFresh(at: stamp) { invalidateInput() }
            if decodeWarning != nil { decodeWarning = nil }
        } else {
            decodeWarning = "A frame could not be displayed."
        }
    }

    private func activeDecoder() -> H264Decoder {
        if let decoder = nativeSlot?.decoder { return decoder }
        precondition(nativeSlot != nil, "Native work requires an admitted slot")
        let created: H264Decoder
        if let makeDecoder {
            created = makeDecoder()
            activeDecoderFormat = .bgra
        } else {
            let format: H264Decoder.PixelFormat = sink.hasLayers ? .native : .bgra
            created = H264Decoder(pixelFormat: format)
            activeDecoderFormat = format
        }
        nativeSlot?.decoder = created
        return created
    }

    private func advanceEpoch() {
        let next = UUID()
        epoch = next
        sink.setEpoch(next)
    }

    /// Invalidates results without cancelling the retained worker. Native calls cannot be
    /// cancelled, so resetting its handle would permit another unbounded concurrent decode.
    private func invalidateInFlightWork() {
        advanceEpoch()
        latestJPEG = nil
        pendingVideo.removeAll()
    }

    private func retireDecoder() {
        pendingNativeUpgrade = false
        // Clearing an idle JPEG or never-used display must not occupy a native
        // worker slot. All four replacement screens may publish in this same turn.
        guard nativeSlot?.decoder != nil else { return }
        decoderNeedsRetirement = true
        startWorkerIfNeeded()
    }

    /// Invalidates in-flight results, queued frames and decoder reference state. Overflow
    /// retains the last picture for context; an orphaned decode uses only the retired decoder.
    private func resetPipelines(keepLastPicture: Bool = false) {
        invalidateInFlightWork()
        retireDecoder()
        clearRates()
        sink.flush(removingDisplayedImage: !keepLastPicture)
        if !keepLastPicture {
            if image != nil { image = nil }
            if frameSize != nil { frameSize = nil }
            if hasLiveVideoLayerFrame { hasLiveVideoLayerFrame = false }
            lastThumbnailAt = nil
        }
        receivedAt = nil
    }

    private func requireKeyframe(requestFromPeer: Bool = true) {
        receivedAt = nil
        needsKeyframe = true
        awaitingDecodedKeyframe = true
        if requestFromPeer {
            onKeyframeNeeded?()
        } else {
            invalidateInput()
            onInputInvalidated?()
        }
    }
}
