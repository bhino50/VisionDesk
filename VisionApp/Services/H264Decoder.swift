import CoreMedia
import CoreVideo
import DeskCore
import Foundation
import VideoToolbox

/// Hardware H.264 decoding for one display.
///
/// The session is rebuilt whenever a keyframe brings parameter sets that differ from the ones
/// it was built with, which is how a resolution change or an encoder restart is absorbed. A
/// decode failure retires the session outright: a decoder that has lost its reference frames
/// would otherwise keep emitting pictures built on state the sender no longer shares.
///
/// Decoding is synchronous on whichever thread calls `decode`, so output order is exactly
/// submission order. The caller is responsible for keeping that off the main actor.
final class H264Decoder: @unchecked Sendable {
    /// Lets the synchronous output handler hand its decoded pixel buffer back without mutating a
    /// captured variable from a `@Sendable` block.
    private final class PixelBufferBox: @unchecked Sendable {
        var pixelBuffer: CVPixelBuffer?
    }

    enum PixelFormat: Sendable {
        case bgra
        case native
    }

    struct DecodedPixelBuffer: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let width: Int
        let height: Int
    }

    enum LiveDecodeOutcome: @unchecked Sendable {
        case pixelBuffer(DecodedPixelBuffer)
        case failed
        case budgetExceeded
    }

    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var sps = Data()
    private var pps = Data()
    private var isInvalidated = false
    private var geometry: H264Geometry?
    private let beforeSessionCreation: () -> Void
    private let beforeFormatCreation: () -> Void
    private let budget: H264DecoderBudget
    private let pixelFormat: PixelFormat
    private var reservation: H264DecoderBudget.Reservation?

    init(beforeSessionCreation: @escaping () -> Void = {},
         budget: H264DecoderBudget = .shared, beforeFormatCreation: @escaping () -> Void = {},
         pixelFormat: PixelFormat = .bgra) {
        self.beforeSessionCreation = beforeSessionCreation
        self.beforeFormatCreation = beforeFormatCreation
        self.budget = budget
        self.pixelFormat = pixelFormat
    }

    deinit { invalidate() }

    enum DecodeOutcome: @unchecked Sendable {
        case image(CGImage)
        case failed
        case budgetExceeded
    }

    private enum PrepareOutcome {
        case ready
        case failed
        case budgetExceeded
    }

    /// Decodes one access unit, or returns nil when it cannot be turned into a picture. A nil
    /// result always means the caller must wait for a keyframe before showing anything again.
    func decode(_ frame: EncodedVideoFrame) -> CGImage? {
        guard case .image(let image) = decodeWithOutcome(frame) else { return nil }
        return image
    }

    func decodePixelBuffer(_ frame: EncodedVideoFrame) -> LiveDecodeOutcome {
        // Re-validated here rather than trusted: this is the last gate before VideoToolbox
        // parses attacker-reachable bytes.
        guard frame.isValid else { return .failed }
        lock.lock()
        defer { lock.unlock() }
        return decodePixelBufferLocked(frame)
    }

    func decodeWithOutcome(_ frame: EncodedVideoFrame) -> DecodeOutcome {
        guard frame.isValid else { return .failed }
        lock.lock()
        defer { lock.unlock() }
        switch decodePixelBufferLocked(frame) {
        case .failed:
            return .failed
        case .budgetExceeded:
            return .budgetExceeded
        case .pixelBuffer(let decoded):
            var created: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(decoded.pixelBuffer, options: nil, imageOut: &created) == noErr,
                  let image = created,
                  image.width == frame.width, image.height == frame.height else {
                tearDownLocked()
                return .failed
            }
            return .image(image)
        }
    }

    static func makeDisplaySampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard formatStatus == noErr, let formatDescription else { return nil }

        // Even with `DisplayImmediately`, CoreMedia expects a valid presentation timestamp.
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        // Per-sample `kCMSampleAttachmentKey_*` keys must be written into the first sample
        // attachment dictionary with `CFDictionarySetValue` (`CMSetAttachment` is for
        // `CMAttachmentBearer` objects and silently leaves a dictionary unchanged).
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0,
              let raw = CFArrayGetValueAtIndex(attachments, 0) else { return nil }
        let dictionary = unsafeBitCast(raw, to: CFMutableDictionary.self)
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
        return sampleBuffer
    }

    private func decodePixelBufferLocked(_ frame: EncodedVideoFrame) -> LiveDecodeOutcome {
        guard !isInvalidated else { return .failed }

        if frame.isKeyframe {
            guard let sps = frame.sps, let pps = frame.pps,
                  let geometry = H264Geometry(sps: sps),
                  geometry.visibleWidth == frame.width, geometry.visibleHeight == frame.height else {
                tearDownLocked()
                return .failed
            }
            switch prepareLocked(sps: sps, pps: pps, geometry: geometry) {
            case .ready:
                break
            case .failed:
                tearDownLocked()
                return .failed
            case .budgetExceeded:
                tearDownLocked()
                return .budgetExceeded
            }
        }
        // A predicted frame that arrives before any usable keyframe has nothing to predict
        // from. There is no fallback that could make it an image.
        guard let geometry, geometry.visibleWidth == frame.width, geometry.visibleHeight == frame.height,
              let session, let formatDescription,
              let sampleBuffer = Self.makeSampleBuffer(payload: frame.payload, format: formatDescription) else { return .failed }

        let box = PixelBufferBox()
        var infoFlags = VTDecodeInfoFlags()
        // No asynchronous flag: the handler runs before this call returns.
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: &infoFlags,
            outputHandler: { status, infoFlags, imageBuffer, _, _ in
                guard status == noErr, !infoFlags.contains(.frameDropped), let imageBuffer else { return }
                box.pixelBuffer = imageBuffer
            }
        )
        guard status == noErr, let pixelBuffer = box.pixelBuffer else {
            tearDownLocked()
            return .failed
        }
        // A sender that lies about its geometry must not get a picture mapped to the wrong grid.
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width == frame.width, height == frame.height else {
            tearDownLocked()
            return .failed
        }
        return .pixelBuffer(DecodedPixelBuffer(pixelBuffer: pixelBuffer, width: width, height: height))
    }

    /// Discards the session without retiring the decoder. The next keyframe rebuilds it.
    func reset() {
        lock.lock()
        tearDownLocked()
        lock.unlock()
    }

    /// Retires the decoder for good. Any later `decode` returns nil.
    func invalidate() {
        lock.lock()
        isInvalidated = true
        tearDownLocked()
        lock.unlock()
    }

    private func prepareLocked(sps: Data, pps: Data, geometry: H264Geometry) -> PrepareOutcome {
        if session != nil, self.sps == sps, self.pps == pps { return .ready }
        tearDownLocked()
        // Reserve before either native parser or decoder can allocate. Concurrent creations
        // cannot both observe the same unclaimed capacity.
        guard let admitted = budget.reserve(for: geometry) else { return .budgetExceeded }
        var retained = false
        defer { if !retained { admitted.release() } }
        beforeFormatCreation()
        guard let format = Self.makeFormatDescription(sps: sps, pps: pps) else { return .failed }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let nativeSize = (Int(dimensions.width), Int(dimensions.height))
        guard nativeSize == (geometry.codedWidth, geometry.codedHeight)
                || nativeSize == (geometry.visibleWidth, geometry.visibleHeight) else { return .failed }
        beforeSessionCreation()
        guard let created = Self.makeSession(format: format, pixelFormat: pixelFormat) else { return .failed }
        self.geometry = geometry
        session = created
        formatDescription = format
        self.sps = sps
        self.pps = pps
        reservation = admitted
        retained = true
        return .ready
    }

    private func tearDownLocked() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        formatDescription = nil
        geometry = nil
        sps = Data()
        pps = Data()
        reservation?.release()
        reservation = nil
    }

    private static func makeFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var format: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { pointerBuffer -> OSStatus in
                    sizes.withUnsafeBufferPointer { sizeBuffer -> OSStatus in
                        guard let pointerBase = pointerBuffer.baseAddress,
                              let sizeBase = sizeBuffer.baseAddress else { return -1 }
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pointerBase,
                            parameterSetSizes: sizeBase,
                            nalUnitHeaderLength: Int32(EncodedVideoFrame.lengthPrefixBytes),
                            formatDescriptionOut: &format
                        )
                    }
                }
            }
        }
        guard status == noErr else { return nil }
        return format
    }

    private static func makeSession(format: CMVideoFormatDescription,
                                    pixelFormat: PixelFormat) -> VTDecompressionSession? {
        let attributes: [CFString: Any]
        switch pixelFormat {
        case .bgra:
            // Asking for BGRA on an IOSurface keeps the picture one conversion away from a
            // CGImage instead of two, and keeps the decode itself zero-copy.
            attributes = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary
            ]
        case .native:
            // Request standard uncompressed NV12 IOSurfaces matching the bitstream's range flag
            // (instead of omitting the key, which can emit opaque lossless-compressed `&8f0`/`&8v0`
            // buffers) for zero-conversion display, Metal compatibility, and reliable rendering.
            let extensions = CMFormatDescriptionGetExtensions(format) as? [CFString: Any]
            let isFullRange = (extensions?[kCMFormatDescriptionExtension_FullRangeVideo] as? Bool) ?? false
            let nv12Format = isFullRange
                ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            attributes = [
                kCVPixelBufferPixelFormatTypeKey: nv12Format,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue as Any
            ]
        }
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            // Null, because each frame carries its own output handler block, so no refcon has
            // to outlive an asynchronous teardown.
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else {
            // A partially-created native session must retire before admission is released.
            if let created { VTDecompressionSessionInvalidate(created) }
            return nil
        }
        _ = VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return created
    }

    private static func makeSampleBuffer(payload: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard payload.count > 0 else { return nil }
        // Bridging through `as NSData` retains `Data`'s backing storage without copying
        // (including slices), while preserving copy-on-write if the caller mutates `Data`.
        let nsData = payload as NSData
        guard nsData.length == payload.count else { return nil }
        let retained = Unmanaged.passRetained(nsData)
        var customBlockSource = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion,
            AllocateBlock: nil,
            FreeBlock: { refCon, _, _ in
                if let refCon { Unmanaged<NSData>.fromOpaque(refCon).release() }
            },
            refCon: retained.toOpaque()
        )
        var blockBuffer: CMBlockBuffer?
        let allocated = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: UnsafeMutableRawPointer(mutating: nsData.bytes),
            blockLength: nsData.length,
            blockAllocator: kCFAllocatorNull,
            customBlockSource: &customBlockSource,
            offsetToData: 0,
            dataLength: nsData.length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocated == kCMBlockBufferNoErr, let blockBuffer else {
            retained.release()
            return nil
        }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = nsData.length
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let created = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        guard created == noErr, let sampleBuffer else { return nil }
        return sampleBuffer
    }
}
