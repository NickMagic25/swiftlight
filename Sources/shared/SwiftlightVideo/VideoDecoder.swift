import Foundation
import CoreVideo
import Metal
import MoonlightAppleVideo
import MoonlightAppleDecoder
import CPyrowaveBridge

/// The decoder package's neutral color value. Swiftlight keeps its Codable
/// diagnostic-export representation below.
public typealias VideoColor = MoonlightAppleDecoder.VideoColor

public enum VideoCodec: String, Codable, Sendable, CaseIterable {
    case hevc, av1, pyrowave
    /// The decoder package codec for HEVC/AV1; PyroWave uses its direct Metal backend.
    var decoderCodec: Codec {
        switch self {
        case .hevc: .hevc
        case .av1: .av1
        case .pyrowave: preconditionFailure("PyroWave uses its direct Metal backend")
        }
    }
    public var hardwareCandidate: Bool {
        if self == .pyrowave { return sp_device_is_supported() != 0 }
        return MoonlightAppleDecoder.VideoDecoder.capability(for: decoderCodec).hardwareDecodeCandidate
    }
    /// Probes the requested profile through the native decoder's bounded hardware
    /// decode check. Call off the UI actor; generic codec support does not establish
    /// support for HEVC range extensions or the AV1 High profile.
    public func hardwareProfileCandidate(bitDepth: Int, chromaFormat: Int) -> Bool {
        guard [8, 10].contains(bitDepth), [1, 3].contains(chromaFormat) else { return false }
        if self == .pyrowave { return sp_device_is_supported() != 0 }
        let query = ProfileQuery(codec: decoderCodec, bitDepth: bitDepth, chromaFormat: chromaFormat == 3 ? .yuv444 : .yuv420)
        guard let value = try? MoonlightAppleDecoder.VideoDecoder.profileCapability(query) else { return false }
        return value.apiAvailable && value.hardwareDecodeCandidate
    }
}

public struct VideoFailure: Error, CustomStringConvertible, Sendable {
    public let operation: String
    public let code: UInt32
    public var description: String { "\(operation): \(String(cString: mav_result_string(mav_result(rawValue: code)))) (\(code))" }
    init(_ operation: String, _ result: mav_result) { self.operation = operation; code = result.rawValue }
    init(_ operation: String, _ error: DecoderError) { self.operation = operation; code = error.code.nativeResult }
}

public struct CompressedFrame: Sendable {
    public var bytes: Data
    public var id: UInt64
    public var presentationTimeNanoseconds: Int64
    public var randomAccess: Bool
    /// These timestamps MUST already be in mav_monotonic_time_ns's clock domain.
    public var arrivalNanoseconds: UInt64
    public var firstPacketNanoseconds: UInt64
    public var transportTiming: TransportFrameTiming?
    /// Optional host-reported duration, not a timestamp in the host's clock domain.
    public var hostProcessingMilliseconds: Double?
    public var pyrowaveFragments: [PyrowavePacketFragment]
    public var pyrowaveCriticalPackets: UInt32
    public var color: VideoColor?
    public init(bytes: Data, id: UInt64, presentationTimeNanoseconds: Int64 = 0, randomAccess: Bool = false,
                arrivalNanoseconds: UInt64 = 0, firstPacketNanoseconds: UInt64 = 0, transportTiming: TransportFrameTiming? = nil,
                hostProcessingMilliseconds: Double? = nil,
                pyrowaveFragments: [PyrowavePacketFragment] = [], pyrowaveCriticalPackets: UInt32 = 0, color: VideoColor? = nil) {
        self.bytes = bytes; self.id = id; self.presentationTimeNanoseconds = presentationTimeNanoseconds
        self.randomAccess = randomAccess; self.arrivalNanoseconds = arrivalNanoseconds; self.firstPacketNanoseconds = firstPacketNanoseconds
        self.transportTiming = transportTiming
        self.hostProcessingMilliseconds = hostProcessingMilliseconds
        self.pyrowaveFragments = pyrowaveFragments; self.pyrowaveCriticalPackets = pyrowaveCriticalPackets
        self.color = color
    }
}

/// Packet boundaries in the flattened access unit. Loss is distinct from zero coefficients.
public struct PyrowavePacketFragment: Sendable {
    public let offset: UInt32
    public let size: UInt32
    public let kind: UInt32
    public init(offset: UInt32, size: UInt32, kind: UInt32) {
        self.offset = offset; self.size = size; self.kind = kind
    }
}

/// Immutable GPU output from Swiftlight's direct PyroWave bridge, exposed through the
/// decoder package's neutral `GPUFrameLease`. It remains a distinct owner over
/// `sp_gpu_frame`: the retained C lease prevents pooled textures from being reused
/// until the last mailbox/render owner releases it, including after decoder destruction.
final class PyrowaveGPUFrame: GPUFrameLease, @unchecked Sendable {
    let handle: OpaquePointer?
    let planes: [any MTLTexture]
    /// The bridge's raw chroma value; the renderer rejects anything except 1 or 3.
    let chromaFormat: UInt32
    var device: any MTLDevice { planes[0].device }
    var chroma: Chroma { chromaFormat == 3 ? .yuv444 : .yuv420 }
    init?(_ handle: OpaquePointer) {
        sp_gpu_frame_retain(handle)
        var planes: [MTLTexture] = []
        for index in 0..<3 {
            guard let pointer = sp_gpu_frame_plane(handle, UInt32(index)),
                  let texture = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue() as? MTLTexture else {
                sp_gpu_frame_release(handle); return nil
            }
            planes.append(texture)
        }
        self.handle = handle; self.planes = planes; chromaFormat = sp_gpu_frame_chroma(handle)
    }
    /// Validation constructs immutable planes without a decoder pool.
    init(planes: [MTLTexture], chromaFormat: UInt32) {
        precondition(!planes.isEmpty, "a GPU frame needs planes")
        handle = nil; self.planes = planes; self.chromaFormat = chromaFormat
    }
    deinit { if let handle { sp_gpu_frame_release(handle) } }
}

public enum SubmissionResult: Sendable, Equatable {
    case accepted, wouldBlock, needsRandomAccess, rejected(UInt32)
}

/// Diagnostic exports keep Swiftlight's existing keys. Values serialized before
/// `hasChromaLocation` existed always supplied their stored siting to the ABI.
extension VideoColor: @retroactive Decodable, @retroactive Encodable {
    private enum CodingKeys: String, CodingKey {
        case primaries, transfer, matrix, fullRange, chromaLocation, mastering, contentLight
        case hasColorDescription, hasRange, hasChromaLocation
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(primaries: try values.decode(UInt16.self, forKey: .primaries),
            transfer: try values.decode(UInt16.self, forKey: .transfer),
            matrix: try values.decode(UInt16.self, forKey: .matrix),
            fullRange: try values.decode(Bool.self, forKey: .fullRange),
            chromaLocation: try values.decode(UInt8.self, forKey: .chromaLocation),
            mastering: try values.decode([UInt8].self, forKey: .mastering),
            contentLight: try values.decode([UInt8].self, forKey: .contentLight),
            hasColorDescription: try values.decode(Bool.self, forKey: .hasColorDescription),
            hasRange: try values.decode(Bool.self, forKey: .hasRange),
            hasChromaLocation: try values.decodeIfPresent(Bool.self, forKey: .hasChromaLocation) ?? true)
    }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(primaries, forKey: .primaries); try values.encode(transfer, forKey: .transfer)
        try values.encode(matrix, forKey: .matrix); try values.encode(fullRange, forKey: .fullRange)
        try values.encode(chromaLocation, forKey: .chromaLocation); try values.encode(mastering, forKey: .mastering)
        try values.encode(contentLight, forKey: .contentLight)
        try values.encode(hasColorDescription, forKey: .hasColorDescription)
        try values.encode(hasRange, forKey: .hasRange); try values.encode(hasChromaLocation, forKey: .hasChromaLocation)
    }
}

/// Decoder-confirmed output format. Width/height describe the decoded image, while
/// negotiated frame rate and dimensions remain separate transport information.
public struct DecodedVideoFormat: Codable, Sendable, Equatable {
    public let codec: VideoCodec
    public let width: Int
    public let height: Int
    public let bitDepth: Int
    /// Actual canonical output sampling: 1 is 4:2:0, 3 is 4:4:4; nil is unavailable.
    public let chromaFormat: UInt32?
    public let color: VideoColor
    public init(codec: VideoCodec, frame: DecodedFrame) {
        self.codec = codec; width = frame.width; height = frame.height; bitDepth = frame.bitDepth
        chromaFormat = frame.chromaFormat; color = frame.color
    }
}

/// Optional, codec-neutral stages from one decoder completion. All timestamps
/// share the native monotonic clock; mapped GPU times carry their own uncertainty.
/// These scalars retain no compressed data, output storage, or native owner.
public struct DecodeStageTiming: Codable, Sendable {
    public let preparationStartNanoseconds: UInt64?
    public let preparationEndNanoseconds: UInt64?
    public let backendStartNanoseconds: UInt64?
    public let backendSubmitNanoseconds: UInt64?
    public let backendReturnNanoseconds: UInt64?
    public let gpuCommitNanoseconds: UInt64?
    public let gpuStartNanoseconds: UInt64?
    public let gpuEndNanoseconds: UInt64?
    public let gpuClockUncertaintyNanoseconds: UInt64?
    public let admissionToPreparationStartMilliseconds: Double?
    public let preparationMilliseconds: Double?
    public let preparationEndToBackendStartMilliseconds: Double?
    public let backendPreparationMilliseconds: Double?
    /// VT DecodeFrame, or PyroWave's upload and Metal encoding call; not GPU time.
    public let backendCallMilliseconds: Double?
    public let backendReturnToCallbackMilliseconds: Double?
    public let backendReturnToGPUCommitMilliseconds: Double?
    public let gpuCommitToStartMilliseconds: Double?
    public let gpuExecutionMilliseconds: Double?
    public let gpuEndToCallbackMilliseconds: Double?
    public let admissionToCallbackMilliseconds: Double?

    /// `trace` is nil when the decoder's optional stage tail is absent or partial;
    /// preparation stages remain available from `timing` in that case.
    init?(timing: CompletionTiming, trace: DecodeTrace?, internalSamples: Int, showExisting: Bool) {
        func interval(_ start: UInt64?, _ end: UInt64?) -> Double? {
            guard let start, let end, start != 0, end >= start else { return nil }
            return Double(end - start) / 1_000_000
        }
        let admission = timing.admissionNanoseconds
        let callback = timing.callbackNanoseconds ?? 0
        func bounded(_ value: UInt64) -> UInt64? {
            guard admission != 0, value >= admission, value != 0,
                  callback == 0 || value <= callback else { return nil }
            return value
        }
        let preparationStart = timing.preparationStartNanoseconds.flatMap(bounded)
        let preparationEnd = timing.preparationEndNanoseconds.flatMap(bounded)
        let validPreparation = interval(preparationStart, preparationEnd) != nil
        preparationStartNanoseconds = validPreparation ? preparationStart : nil
        preparationEndNanoseconds = validPreparation ? preparationEnd : nil
        // Multi-sample and show-existing completions do not describe one new GPU
        // decode. Preparation remains meaningful; backend stages stay unavailable.
        let backend = internalSamples == 1 && !showExisting ? trace : nil
        func stage(_ value: UInt64?) -> UInt64? { value.flatMap(bounded) }
        backendStartNanoseconds = stage(backend?.backendStartNanoseconds)
        backendSubmitNanoseconds = stage(backend?.backendSubmitNanoseconds)
        backendReturnNanoseconds = stage(backend?.backendReturnNanoseconds)
        gpuCommitNanoseconds = stage(backend?.gpuCommitNanoseconds)
        let start = stage(backend?.gpuStartNanoseconds)
        let end = stage(backend?.gpuEndNanoseconds)
        let uncertainty = backend?.gpuClockUncertaintyNanoseconds
        let followsCommit = gpuCommitNanoseconds == nil || interval(gpuCommitNanoseconds, start) != nil
        let validGPU = followsCommit && interval(start, end) != nil && uncertainty.map { $0 <= 1_000_000 } == true
        gpuStartNanoseconds = validGPU ? start : nil; gpuEndNanoseconds = validGPU ? end : nil
        gpuClockUncertaintyNanoseconds = validGPU ? uncertainty : nil
        admissionToPreparationStartMilliseconds = interval(admission, preparationStartNanoseconds)
        preparationMilliseconds = interval(preparationStartNanoseconds, preparationEndNanoseconds)
        preparationEndToBackendStartMilliseconds = interval(preparationEndNanoseconds, backendStartNanoseconds)
        backendPreparationMilliseconds = interval(backendStartNanoseconds, backendSubmitNanoseconds)
        backendCallMilliseconds = interval(backendSubmitNanoseconds, backendReturnNanoseconds)
        backendReturnToCallbackMilliseconds = interval(backendReturnNanoseconds, callback)
        backendReturnToGPUCommitMilliseconds = interval(backendReturnNanoseconds, gpuCommitNanoseconds)
        gpuCommitToStartMilliseconds = interval(gpuCommitNanoseconds, gpuStartNanoseconds)
        gpuExecutionMilliseconds = interval(gpuStartNanoseconds, gpuEndNanoseconds)
        gpuEndToCallbackMilliseconds = interval(gpuEndNanoseconds, callback)
        admissionToCallbackMilliseconds = interval(admission, callback)
        guard preparationStartNanoseconds != nil || backendStartNanoseconds != nil ||
              backendSubmitNanoseconds != nil || backendReturnNanoseconds != nil ||
              gpuCommitNanoseconds != nil || gpuStartNanoseconds != nil else { return nil }
    }
}

/// Immutable after construction. Output storage is the decoder package's neutral
/// `VideoFrame`, already retained before the decoder callback returned. Decoder output
/// pixels are immutable; only CoreVideo/Metal read them. Passing this owner between the
/// locked mailbox and render queue is safe, never raw plane pointers.
public final class DecodedFrame: @unchecked Sendable {
    private static let ownership = FrameOwnership()
    /// Output storage (pixel buffer or GPU planes); nil for metadata-only frames.
    public let videoFrame: (any VideoFrame)?
    public var pixelBuffer: CVPixelBuffer? {
        if case .pixelBuffer(let buffer)? = videoFrame?.storage { buffer } else { nil }
    }
    /// Swiftlight's direct PyroWave lease, when the GPU storage came from that bridge.
    var gpuFrame: PyrowaveGPUFrame? {
        if case .gpuPlanes(let lease)? = videoFrame?.storage { lease as? PyrowaveGPUFrame } else { nil }
    }
    public let id: UInt64
    public let generation: UInt64
    public let width: Int
    public let height: Int
    public let bitDepth: Int
    public let color: VideoColor
    /// Identified from actual storage and plane geometry rather than the request.
    public var chromaFormat: UInt32? {
        switch videoFrame?.storage {
        case .gpuPlanes(let lease)?:
            let raw = (lease as? PyrowaveGPUFrame)?.chromaFormat ?? lease.chroma.nativeFormat
            return [UInt32(1), 3].contains(raw) ? raw : nil
        case .pixelBuffer(let pixelBuffer)?:
            guard let layout = try? CanonicalVideoBufferLayout.validated(buffer: pixelBuffer,
                width: width, height: height, bitDepth: bitDepth) else { return nil }
            return layout.chromaDivisor == 1 ? 3 : 1
        case nil: return nil
        }
    }
    public let callbackNanoseconds: UInt64
    /// Zero means unavailable. These share mav_monotonic_time_ns's clock domain.
    public let firstPacketNanoseconds: UInt64
    public let scheduledArrivalNanoseconds: UInt64
    public let admissionNanoseconds: UInt64
    /// Single-sample decode only; zero for aggregate or show-existing completions.
    public let vtSubmitNanoseconds: UInt64
    public let decodeStages: DecodeStageTiming?
    public let transportStages: TransportStageTiming?
    public let hostProcessingMilliseconds: Double?
    public let hardwareAccelerated: Bool
    /// Visible source pixels, with top-left origin to match input coordinates and Metal.
    public var contentRect: CGRect { videoFrame?.contentRect ?? CGRect(x: 0, y: 0, width: width, height: height) }
    public convenience init(pixelBuffer: CVPixelBuffer?, id: UInt64, generation: UInt64 = 0, width: Int, height: Int,
                bitDepth: Int, color: VideoColor, callbackNanoseconds: UInt64 = 0, hardwareAccelerated: Bool = false,
                firstPacketNanoseconds: UInt64 = 0, admissionNanoseconds: UInt64 = 0,
                hostProcessingMilliseconds: Double? = nil,
                scheduledArrivalNanoseconds: UInt64 = 0, vtSubmitNanoseconds: UInt64 = 0,
                decodeStages: DecodeStageTiming? = nil, transportStages: TransportStageTiming? = nil) {
        self.init(videoFrame: pixelBuffer.map { DecodedVideoFrame(pixelBuffer: $0, width: width, height: height, bitDepth: bitDepth, color: color) },
            id: id, generation: generation, width: width, height: height,
            bitDepth: bitDepth, color: color, callbackNanoseconds: callbackNanoseconds, hardwareAccelerated: hardwareAccelerated,
            firstPacketNanoseconds: firstPacketNanoseconds, admissionNanoseconds: admissionNanoseconds,
            hostProcessingMilliseconds: hostProcessingMilliseconds, scheduledArrivalNanoseconds: scheduledArrivalNanoseconds,
            vtSubmitNanoseconds: vtSubmitNanoseconds, decodeStages: decodeStages, transportStages: transportStages)
    }
    /// PyroWave and validation frames with GPU planes.
    convenience init(pixelBuffer: CVPixelBuffer?, gpuFrame: PyrowaveGPUFrame?, id: UInt64, generation: UInt64, width: Int, height: Int,
         bitDepth: Int, color: VideoColor, callbackNanoseconds: UInt64, hardwareAccelerated: Bool,
         firstPacketNanoseconds: UInt64, admissionNanoseconds: UInt64, hostProcessingMilliseconds: Double?,
         scheduledArrivalNanoseconds: UInt64, vtSubmitNanoseconds: UInt64, decodeStages: DecodeStageTiming? = nil, transportStages: TransportStageTiming? = nil) {
        let storage: (any VideoFrame)? = if let gpuFrame {
            DecodedVideoFrame(lease: gpuFrame, width: width, height: height, bitDepth: bitDepth, color: color)
        } else {
            pixelBuffer.map { DecodedVideoFrame(pixelBuffer: $0, width: width, height: height, bitDepth: bitDepth, color: color) }
        }
        self.init(videoFrame: storage, id: id, generation: generation, width: width, height: height, bitDepth: bitDepth,
            color: color, callbackNanoseconds: callbackNanoseconds, hardwareAccelerated: hardwareAccelerated,
            firstPacketNanoseconds: firstPacketNanoseconds, admissionNanoseconds: admissionNanoseconds,
            hostProcessingMilliseconds: hostProcessingMilliseconds, scheduledArrivalNanoseconds: scheduledArrivalNanoseconds,
            vtSubmitNanoseconds: vtSubmitNanoseconds, decodeStages: decodeStages, transportStages: transportStages)
    }
    init(videoFrame: (any VideoFrame)?, id: UInt64, generation: UInt64, width: Int, height: Int,
         bitDepth: Int, color: VideoColor, callbackNanoseconds: UInt64, hardwareAccelerated: Bool,
         firstPacketNanoseconds: UInt64, admissionNanoseconds: UInt64, hostProcessingMilliseconds: Double?,
         scheduledArrivalNanoseconds: UInt64, vtSubmitNanoseconds: UInt64, decodeStages: DecodeStageTiming?, transportStages: TransportStageTiming?) {
        self.videoFrame = videoFrame
        self.id = id; self.generation = generation; self.width = width; self.height = height
        self.bitDepth = bitDepth; self.color = color; self.callbackNanoseconds = callbackNanoseconds; self.hardwareAccelerated = hardwareAccelerated
        self.firstPacketNanoseconds = firstPacketNanoseconds; self.admissionNanoseconds = admissionNanoseconds
        self.scheduledArrivalNanoseconds = scheduledArrivalNanoseconds; self.vtSubmitNanoseconds = vtSubmitNanoseconds
        self.decodeStages = decodeStages; self.transportStages = transportStages
        self.hostProcessingMilliseconds = hostProcessingMilliseconds
        Self.ownership.acquire()
    }
    deinit { Self.ownership.release() }
    public static var ownershipStatistics: FrameOwnershipStatistics { ownership.snapshot }
}

public struct FrameOwnershipStatistics: Codable, Sendable {
    public var acquired: UInt64 = 0
    public var released: UInt64 = 0
    public var live: UInt64 = 0
    public var highWater: UInt64 = 0
}
/// Process-wide diagnostic counters are protected by one lock, never expose buffers.
private final class FrameOwnership: @unchecked Sendable {
    let lock = NSLock()
    var state = FrameOwnershipStatistics()
    func acquire() { lock.lock(); state.acquired += 1; state.live += 1; state.highWater = max(state.highWater, state.live); lock.unlock() }
    func release() { lock.lock(); state.released += 1; state.live -= 1; lock.unlock() }
    var snapshot: FrameOwnershipStatistics { lock.lock(); defer { lock.unlock() }; return state }
}

/// A recent bounded sample window. Empty or invalid-only windows have no duration.
/// Durations are never substituted with zero when the corresponding clock is absent.
public struct TimingSummary: Codable, Sendable, Equatable {
    public let count: Int
    public let minimumMilliseconds: Double?
    public let maximumMilliseconds: Double?
    public let averageMilliseconds: Double?
    public init(milliseconds: [Double]) {
        let valid = milliseconds.suffix(1024).filter { $0.isFinite && $0 >= 0 }
        count = valid.count; minimumMilliseconds = valid.min(); maximumMilliseconds = valid.max()
        averageMilliseconds = valid.isEmpty ? nil : valid.reduce(0) { $0 + $1 / Double(valid.count) }
    }
}

public struct DecoderStatistics: Codable, Sendable {
    public var accepted: UInt64 = 0
    public var completed: UInt64 = 0
    public var output: UInt64 = 0
    public var noDisplay: UInt64 = 0
    public var failed: UInt64 = 0
    public var cancelled: UInt64 = 0
    public var dropped: UInt64 = 0
    public var rejected: UInt64 = 0
    public var wouldBlock: UInt64 = 0
    public var skippedForPresentation: UInt64 = 0
    public var takenForPresentation: UInt64 = 0
    public var staleOutput: UInt64 = 0
    public var outstanding: UInt64 = 0
    public var outstandingHighWater: UInt64 = 0
    public var mailboxHighWater: UInt64 = 0
    public var internalSamples: UInt64 = 0
    public var showExisting: UInt64 = 0
    public var hardwareValidated: Bool = false
    public var lastBackendStatus: Int32 = 0
    public var lastResult: UInt32 = 0
    public var failureDescription: String? {
        guard failed != 0 || lastResult != 0 else { return nil }
        return "\(String(cString: mav_result_string(mav_result(rawValue: lastResult)))) (decoder \(lastResult), backend \(lastBackendStatus))"
    }
    public var terminalIDs: [UInt64] = []
    public var admissionToTerminalMilliseconds: [Double] = []
    public var singleSampleVTSubmitToCallbackMilliseconds: [Double] = []
    /// Last 1024 successful PyroWave outputs, from native admission through the
    /// GPU completion callback. Includes CPU preparation, upload and GPU queueing.
    /// Optional so older diagnostic exports without this additive field still decode.
    public var pyrowaveAdmissionToCallbackMilliseconds: [Double]?
    /// Codec-specific native decode intervals, excluding rendering/presentation.
    /// HEVC/AV1 use single-sample VT submit→callback; PyroWave includes preparation.
    public var decodeTime: TimingSummary {
        let pyrowave = pyrowaveAdmissionToCallbackMilliseconds ?? []
        return TimingSummary(milliseconds: pyrowave.isEmpty ? singleSampleVTSubmitToCallbackMilliseconds : pyrowave)
    }
    mutating func recordPyrowaveDecodeTime(admissionNanoseconds: UInt64, callbackNanoseconds: UInt64) {
        guard admissionNanoseconds != 0, callbackNanoseconds >= admissionNanoseconds else { return }
        if pyrowaveAdmissionToCallbackMilliseconds == nil { pyrowaveAdmissionToCallbackMilliseconds = [] }
        if pyrowaveAdmissionToCallbackMilliseconds?.count == 1024 { pyrowaveAdmissionToCallbackMilliseconds?.removeFirst() }
        pyrowaveAdmissionToCallbackMilliseconds?.append(Double(callbackNanoseconds - admissionNanoseconds) / 1_000_000)
    }
}

/// Per-submit metadata. HEVC/AV1 pass it as the decoder package's per-submit context,
/// which returns it exactly once with the terminal completion and drops it on
/// synchronous rejection. PyroWave transfers one retain to its C terminal callback
/// only for accepted AUs. No buffer or compressed bytes live here, and bounded
/// admission limits pending instances.
final class SubmissionMetadata: Sendable {
    let hostProcessingMilliseconds: Double?
    let color: VideoColor?
    let arrivalNanoseconds: UInt64
    let firstPacketNanoseconds: UInt64
    let transportTiming: TransportFrameTiming?
    init(_ frame: CompressedFrame, fallbackColor: VideoColor? = nil) {
        hostProcessingMilliseconds = frame.hostProcessingMilliseconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        color = frame.color ?? fallbackColor
        arrivalNanoseconds = frame.arrivalNanoseconds; firstPacketNanoseconds = frame.firstPacketNanoseconds
        transportTiming = frame.transportTiming
    }
}

/// One terminal completion in the mailbox's codec-neutral vocabulary, normalized from
/// the decoder package's `DecodeCompletion` (HEVC/AV1) or the direct PyroWave bridge.
struct TerminalRecord {
    var frameID: UInt64
    var generation: UInt64
    var status: DecodeCompletion.Status
    /// Native `mav_result` raw value; 0 is OK.
    var result: UInt32
    var backendStatus: Int32
    var frame: (any VideoFrame)?
    var width: Int, height: Int, bitDepth: Int
    var color: VideoColor
    var hardwareAccelerated: Bool
    var internalSamples: Int
    var showExisting: Bool
    var timing: CompletionTiming
    var trace: DecodeTrace?
    var metadata: SubmissionMetadata?
    var pyrowave: Bool

    init(_ completion: DecodeCompletion) {
        frameID = completion.frameID; generation = completion.generation; status = completion.status
        result = completion.error?.code.nativeResult ?? MAV_OK.rawValue; backendStatus = completion.backendStatus
        frame = completion.frame; width = completion.width; height = completion.height; bitDepth = completion.bitDepth
        color = completion.color; hardwareAccelerated = completion.hardwareAccelerated
        internalSamples = completion.internalSamples; showExisting = completion.showExistingFrame
        timing = completion.timing; trace = completion.trace
        metadata = completion.context as? SubmissionMetadata; pyrowave = false
    }
    init(frameID: UInt64, generation: UInt64, status: DecodeCompletion.Status, result: UInt32, backendStatus: Int32,
         frame: (any VideoFrame)?, width: Int, height: Int, bitDepth: Int, color: VideoColor, hardwareAccelerated: Bool,
         internalSamples: Int, showExisting: Bool, timing: CompletionTiming, trace: DecodeTrace?,
         metadata: SubmissionMetadata?, pyrowave: Bool) {
        self.frameID = frameID; self.generation = generation; self.status = status; self.result = result
        self.backendStatus = backendStatus; self.frame = frame; self.width = width; self.height = height
        self.bitDepth = bitDepth; self.color = color; self.hardwareAccelerated = hardwareAccelerated
        self.internalSamples = internalSamples; self.showExisting = showExisting; self.timing = timing
        self.trace = trace; self.metadata = metadata; self.pyrowave = pyrowave
    }
}

/// Callback state has a single lock, held only while manipulating fixed/bounded data.
/// No decoder/control call or external closure executes under this lock.
final class CompletionMailbox: @unchecked Sendable {
    let lock = NSLock()
    var latest: DecodedFrame?
    var statistics = DecoderStatistics()
    var suppressOutput = false
    var frameAvailableHandler: (@Sendable () -> Void)?
    func complete(_ value: TerminalRecord) {
        let metadata = value.metadata, timing = value.timing
        let singleSample = value.internalSamples == 1 && !value.showExisting
        // The output is already retained by the decoder package (or the PyroWave lease).
        let frame = value.frame.map { output in DecodedFrame(videoFrame: output, id: value.frameID,
            generation: value.generation, width: value.width, height: value.height, bitDepth: value.bitDepth,
            color: value.color, callbackNanoseconds: timing.callbackNanoseconds ?? 0,
            hardwareAccelerated: value.hardwareAccelerated,
            firstPacketNanoseconds: timing.firstPacketNanoseconds ?? 0,
            admissionNanoseconds: timing.admissionNanoseconds, hostProcessingMilliseconds: metadata?.hostProcessingMilliseconds,
            scheduledArrivalNanoseconds: timing.scheduledArrivalNanoseconds ?? 0,
            vtSubmitNanoseconds: singleSample ? timing.vtSubmitNanoseconds ?? 0 : 0,
            decodeStages: DecodeStageTiming(timing: timing, trace: value.trace,
                internalSamples: value.internalSamples, showExisting: value.showExisting),
            transportStages: metadata.flatMap { metadata in
                metadata.transportTiming.map { TransportStageTiming($0, firstPacket: metadata.firstPacketNanoseconds,
                    enqueue: metadata.arrivalNanoseconds, admission: timing.admissionNanoseconds) }
            }) }
        var available: (@Sendable () -> Void)?
        lock.lock()
        statistics.completed += 1
        let recoverableDrop = value.status == .dropped && value.result == MAV_MALFORMED_INPUT.rawValue
        if !recoverableDrop && (value.result != MAV_OK.rawValue || value.backendStatus != 0) {
            statistics.lastBackendStatus = value.backendStatus; statistics.lastResult = value.result
        }
        statistics.internalSamples += UInt64(value.internalSamples)
        statistics.showExisting += value.showExisting ? 1 : 0
        if statistics.terminalIDs.count == 256 { statistics.terminalIDs.removeFirst() }
        statistics.terminalIDs.append(value.frameID)
        if let callback = timing.callbackNanoseconds, callback >= timing.admissionNanoseconds, timing.admissionNanoseconds != 0 {
            if statistics.admissionToTerminalMilliseconds.count == 1024 { statistics.admissionToTerminalMilliseconds.removeFirst() }
            statistics.admissionToTerminalMilliseconds.append(Double(callback - timing.admissionNanoseconds) / 1_000_000)
        }
        if let callback = timing.callbackNanoseconds, let submit = timing.vtSubmitNanoseconds, singleSample,
           callback >= submit, submit != 0 {
            if statistics.singleSampleVTSubmitToCallbackMilliseconds.count == 1024 { statistics.singleSampleVTSubmitToCallbackMilliseconds.removeFirst() }
            statistics.singleSampleVTSubmitToCallbackMilliseconds.append(Double(callback - submit) / 1_000_000)
        }
        switch value.status {
        case .output:
            statistics.output += 1
            if value.pyrowave, value.frame != nil, let callback = timing.callbackNanoseconds {
                statistics.recordPyrowaveDecodeTime(admissionNanoseconds: timing.admissionNanoseconds,
                    callbackNanoseconds: callback)
            }
            statistics.hardwareValidated = statistics.hardwareValidated || value.hardwareAccelerated
            if suppressOutput { statistics.staleOutput += 1 }
            else if let frame {
                if latest != nil { statistics.skippedForPresentation += 1 }
                latest = frame; statistics.mailboxHighWater = 1
                available = frameAvailableHandler
            }
        case .noDisplay: statistics.noDisplay += 1
        case .failed: statistics.failed += 1
        case .cancelled: statistics.cancelled += 1
        case .dropped: statistics.dropped += 1
        }
        lock.unlock()
        available?()
    }
}

private func nativeResult(_ result: sp_result) -> mav_result {
    switch result {
    case SP_OK: MAV_OK
    case SP_WOULD_BLOCK: MAV_WOULD_BLOCK
    case SP_MALFORMED: MAV_MALFORMED_INPUT
    case SP_INVALID: MAV_INVALID_ARGUMENT
    case SP_CLOSED: MAV_CLOSED
    case SP_TIMEOUT: MAV_TIMEOUT
    default: MAV_DECODER_FAILED
    }
}

/// Convert metadata into the shared mailbox vocabulary; PyroWave never enters
/// MoonlightAppleVideo's decoder, parser or output ownership APIs.
private func pyrowaveCompletion(_ context: UnsafeMutableRawPointer?, _ completion: UnsafePointer<sp_completion>?) {
    guard let context, let completion else { return }
    let source = completion.pointee
    // Consumes the single retain transferred at admission.
    let metadata = source.context.map { Unmanaged<SubmissionMetadata>.fromOpaque($0).takeRetainedValue() }
    let status: DecodeCompletion.Status
    var result = nativeResult(source.result)
    switch source.status {
    case SP_OUTPUT: status = .output
    case SP_CANCELLED: status = .cancelled; result = MAV_OK
    case SP_DROPPED: status = .dropped
    default: status = .failed
    }
    // Normalized through the native representation, as the C ABI would.
    let color = VideoColor((metadata?.color ?? VideoColor()).native)
    let width = Int(source.width), height = Int(source.height), bitDepth = Int(source.bit_depth)
    let timing = CompletionTiming(
        firstPacketNanoseconds: metadata.flatMap { $0.firstPacketNanoseconds != 0 ? $0.firstPacketNanoseconds : nil },
        scheduledArrivalNanoseconds: metadata.flatMap { $0.arrivalNanoseconds != 0 ? $0.arrivalNanoseconds : nil },
        admissionNanoseconds: source.admission_ns,
        preparationStartNanoseconds: source.preparation_start_ns, preparationEndNanoseconds: source.preparation_end_ns,
        callbackNanoseconds: source.callback_ns)
    let execution = source.gpu_start_ns != 0 && source.gpu_end_ns != 0
    let trace = DecodeTrace(backendStartNanoseconds: source.backend_start_ns, backendSubmitNanoseconds: source.backend_submit_ns,
        backendReturnNanoseconds: source.backend_return_ns, gpuCommitNanoseconds: source.gpu_commit_ns,
        gpuStartNanoseconds: execution ? source.gpu_start_ns : nil, gpuEndNanoseconds: execution ? source.gpu_end_ns : nil,
        gpuClockUncertaintyNanoseconds: execution ? source.gpu_clock_uncertainty_ns : nil)
    let frame: (any VideoFrame)? = source.gpu_frame.flatMap { PyrowaveGPUFrame($0) }.map {
        DecodedVideoFrame(lease: $0, width: width, height: height, bitDepth: bitDepth, color: color)
    }
    Unmanaged<CompletionMailbox>.fromOpaque(context).takeUnretainedValue().complete(TerminalRecord(
        frameID: source.frame_id, generation: source.generation, status: status, result: result.rawValue,
        backendStatus: source.backend_status, frame: frame, width: width, height: height, bitDepth: bitDepth,
        color: color, hardwareAccelerated: source.status == SP_OUTPUT, internalSamples: 1, showExisting: false,
        timing: timing, trace: trace, metadata: metadata, pyrowave: true))
}

/// Every submit/control operation runs synchronously on worker; callers must not call
/// from that private queue. HEVC/AV1 go through the decoder package facade, whose
/// completions only touch the mailbox; PyroWave uses its direct bridge. close joins
/// destruction before the mailbox can deinitialize. No pointer is exposed outside this owner.
public final class VideoDecoder: @unchecked Sendable {
    public let codec: VideoCodec
    private let worker = DispatchQueue(label: "net.swiftlight.video.decoder", qos: .userInteractive)
    private let mailbox = CompletionMailbox()
    // Mutated only on worker.
    private var native: MoonlightAppleDecoder.VideoDecoder?
    private var pyrowaveHandle: OpaquePointer?
    private let fallbackColor: VideoColor?
    public init(codec: VideoCodec, maxFramesInFlight: Int = 2, width: Int = 0, height: Int = 0,
                bitDepth: Int = 0, chromaFormat: UInt32 = 0, fallbackColor: VideoColor? = nil) throws {
        self.codec = codec; self.fallbackColor = fallbackColor
        if codec == .pyrowave {
            guard width > 0, height > 0, width <= 16384, height <= 16384,
                  bitDepth == 8 || bitDepth == 10, chromaFormat == 1 || chromaFormat == 3 else {
                throw VideoFailure("configure PyroWave", MAV_INVALID_ARGUMENT)
            }
            var config = sp_config(width: UInt32(width), height: UInt32(height), bit_depth: UInt32(bitDepth),
                chroma: chromaFormat, max_frames_in_flight: UInt32(max(1, min(maxFramesInFlight, 2))))
            let result = sp_decoder_create(&config, pyrowaveCompletion,
                Unmanaged.passUnretained(mailbox).toOpaque(), &pyrowaveHandle)
            guard result == SP_OK else { throw VideoFailure("create PyroWave Metal decoder", nativeResult(result)) }
            return
        }
        guard width >= 0, height >= 0, width <= 16384, height <= 16384,
              bitDepth == 0 || bitDepth == 8 || bitDepth == 10,
              chromaFormat == 0 || chromaFormat == 1 || chromaFormat == 3 else { throw VideoFailure("configure decoder", MAV_INVALID_ARGUMENT) }
        var configuration = DecoderConfiguration(codec: codec.decoderCodec)
        configuration.maxFramesInFlight = max(1, min(maxFramesInFlight, 16))
        configuration.hardwarePolicy = .required
        configuration.width = width; configuration.height = height; configuration.bitDepth = bitDepth
        configuration.chromaFormat = switch chromaFormat { case 1: .yuv420; case 3: .yuv444; default: .inferred }
        configuration.fallbackColor = fallbackColor
        // The facade owns completion delivery; its closure keeps the mailbox alive until
        // the last terminal completion, including after this owner is released.
        let mailbox = self.mailbox
        do {
            native = try MoonlightAppleDecoder.VideoDecoder(configuration, onCompletion: { mailbox.complete(TerminalRecord($0)) })
        } catch {
            throw VideoFailure("create hardware \(codec.rawValue) decoder", error)
        }
    }
    deinit { _ = try? close() }

    public func canRecoverOnNextFrame(from code: UInt32) -> Bool {
        codec == .pyrowave && code == MAV_MALFORMED_INPUT.rawValue
    }

    public func submit(_ frame: CompressedFrame) -> SubmissionResult {
        worker.sync { () -> SubmissionResult in
            if codec == .pyrowave { return submitPyrowave(frame) }
            guard let native else { return .rejected(MAV_CLOSED.rawValue) }
            guard !frame.bytes.isEmpty, frame.bytes.count <= 64 * 1024 * 1024 else {
                mailbox.lock.lock(); mailbox.statistics.rejected += 1; mailbox.lock.unlock()
                return .rejected(MAV_INVALID_ARGUMENT.rawValue)
            }
            var unit = AccessUnit(frame.bytes, frameID: frame.id, presentationTime: .nanoseconds(frame.presentationTimeNanoseconds))
            unit.randomAccess = frame.randomAccess
            unit.scheduledArrivalNanoseconds = frame.arrivalNanoseconds; unit.firstPacketNanoseconds = frame.firstPacketNanoseconds
            unit.color = frame.color
            let result: mav_result
            do throws(DecoderError) {
                // The facade returns the metadata context exactly once with the terminal
                // completion, and drops it on wouldBlock or synchronous rejection.
                result = try native.submit(unit, context: SubmissionMetadata(frame)) == .accepted ? MAV_OK : MAV_WOULD_BLOCK
            } catch {
                result = mav_result(rawValue: error.code.nativeResult)
            }
            // An inline terminal may already be recorded. Never hold the mailbox lock
            // across submit; update accepted after return and reconcile under the lock.
            let peakOutstanding = native.metrics()?.peakOutstanding ?? 0
            mailbox.lock.lock(); defer { mailbox.lock.unlock() }
            if result == MAV_OK { mailbox.statistics.accepted += 1 }
            else if result == MAV_WOULD_BLOCK { mailbox.statistics.wouldBlock += 1 }
            else { mailbox.statistics.rejected += 1 }
            mailbox.statistics.outstanding = mailbox.statistics.accepted >= mailbox.statistics.completed ? mailbox.statistics.accepted - mailbox.statistics.completed : 0
            mailbox.statistics.outstandingHighWater = max(mailbox.statistics.outstandingHighWater, peakOutstanding)
            switch result {
            case MAV_OK: return .accepted
            case MAV_WOULD_BLOCK: return .wouldBlock
            case MAV_NEED_RANDOM_ACCESS: return .needsRandomAccess
            default: return .rejected(result.rawValue)
            }
        }
    }

    /// The bridge borrows Data through this call and uploads validated records
    /// before return. Only immutable metadata and GPU leases survive admission.
    private func submitPyrowave(_ frame: CompressedFrame) -> SubmissionResult {
        guard let pyrowaveHandle else { return .rejected(MAV_CLOSED.rawValue) }
        let metadata = Unmanaged.passRetained(SubmissionMetadata(frame, fallbackColor: fallbackColor))
        let fragments = frame.pyrowaveFragments.map { sp_fragment(offset: $0.offset, size: $0.size, kind: $0.kind) }
        let result = frame.bytes.withUnsafeBytes { bytes in
            fragments.withUnsafeBufferPointer { packets in
                var unit = sp_access_unit(bytes: bytes.baseAddress, size: bytes.count,
                    fragments: packets.baseAddress, fragment_count: packets.count,
                    critical_packets: frame.pyrowaveCriticalPackets, frame_id: frame.id, context: metadata.toOpaque())
                return sp_decoder_submit(pyrowaveHandle, &unit)
            }
        }
        if result != SP_OK { metadata.release() }
        mailbox.lock.lock(); defer { mailbox.lock.unlock() }
        if result == SP_OK { mailbox.statistics.accepted += 1 }
        else if result == SP_WOULD_BLOCK { mailbox.statistics.wouldBlock += 1 }
        else { mailbox.statistics.rejected += 1 }
        let outstanding = mailbox.statistics.accepted >= mailbox.statistics.completed ? mailbox.statistics.accepted - mailbox.statistics.completed : 0
        mailbox.statistics.outstandingHighWater = max(mailbox.statistics.outstandingHighWater, outstanding)
        switch result {
        case SP_OK: return .accepted
        case SP_WOULD_BLOCK: return .wouldBlock
        default: return .rejected(nativeResult(result).rawValue)
        }
    }

    /// Event-driven capacity wait; use a bounded timeout on the video worker.
    /// A wake is not a reservation. Retry the same unconsumed access unit.
    public func waitForCapacity(timeoutNanoseconds: UInt64 = 50_000_000) throws {
        try worker.sync {
            if let pyrowaveHandle {
                let result = nativeResult(sp_decoder_wait_for_capacity(pyrowaveHandle, timeoutNanoseconds))
                guard result == MAV_OK else { throw VideoFailure("wait for capacity", result) }
                return
            }
            guard let native else { throw VideoFailure("wait for capacity", MAV_CLOSED) }
            let timeout = Duration.nanoseconds(Int64(clamping: timeoutNanoseconds))
            let available: Bool
            do throws(DecoderError) { available = try native.waitForCapacity(timeout: timeout) }
            catch { throw VideoFailure("wait for capacity", error) }
            guard available else { throw VideoFailure("wait for capacity", MAV_TIMEOUT) }
        }
    }
    public func drain() throws {
        try worker.sync {
            if let pyrowaveHandle {
                let result = nativeResult(sp_decoder_drain(pyrowaveHandle))
                guard result == MAV_OK else { throw VideoFailure("drain", result) }
                return
            }
            guard let native else { throw VideoFailure("drain", MAV_CLOSED) }
            do throws(DecoderError) { try native.drain() } catch { throw VideoFailure("drain", error) }
        }
    }
    public func reset() throws {
        try worker.sync {
            guard native != nil || pyrowaveHandle != nil else { throw VideoFailure("reset", MAV_CLOSED) }
            mailbox.lock.lock(); mailbox.suppressOutput = true
            if mailbox.latest != nil { mailbox.statistics.skippedForPresentation += 1 }
            mailbox.latest = nil; mailbox.lock.unlock()
            defer { mailbox.lock.lock(); mailbox.suppressOutput = false; mailbox.lock.unlock() }
            if let pyrowaveHandle {
                let result = nativeResult(sp_decoder_reset(pyrowaveHandle))
                guard result == MAV_OK else { throw VideoFailure("reset", result) }
                return
            }
            do throws(DecoderError) { try native!.reset() } catch { throw VideoFailure("reset", error) }
        }
    }
    public func close() throws {
        try worker.sync {
            guard native != nil || pyrowaveHandle != nil else { return }
            mailbox.lock.lock(); mailbox.suppressOutput = true
            mailbox.frameAvailableHandler = nil
            if mailbox.latest != nil { mailbox.statistics.skippedForPresentation += 1 }
            mailbox.latest = nil; mailbox.lock.unlock()
            if let pyrowaveHandle {
                let result = nativeResult(sp_decoder_destroy(pyrowaveHandle))
                if result != MAV_WOULD_BLOCK && result != MAV_REENTRANT_CALL { self.pyrowaveHandle = nil }
                guard result == MAV_OK else { throw VideoFailure("destroy", result) }
                return
            }
            do throws(DecoderError) {
                try native!.close()
                native = nil
            } catch {
                // busy/reentrantCall: nothing happened and the decoder stays open. Any
                // other result means the native decoder is gone (C destroy rule).
                if error.code != .busy && error.code != .reentrantCall { native = nil }
                throw VideoFailure("destroy", error)
            }
        }
    }
    public func takeLatestFrame() -> DecodedFrame? {
        mailbox.lock.lock(); defer { mailbox.lock.unlock() }
        let result = mailbox.latest; mailbox.latest = nil
        if result != nil { mailbox.statistics.takenForPresentation += 1 }
        return result
    }
    /// Notification only: invoked on the decoder completion thread after releasing
    /// the mailbox lock. Signal a presentation queue; never call submit/control from
    /// this closure. A notification already extracted may finish after replacement.
    public func setFrameAvailableHandler(_ handler: (@Sendable () -> Void)?) {
        mailbox.lock.lock(); mailbox.frameAvailableHandler = handler; mailbox.lock.unlock()
    }
    public var statistics: DecoderStatistics {
        mailbox.lock.lock(); defer { mailbox.lock.unlock() }
        var result = mailbox.statistics
        result.outstanding = result.accepted >= result.completed ? result.accepted - result.completed : 0
        return result
    }
    public static var monotonicNanoseconds: UInt64 { mav_monotonic_time_ns() }
}
