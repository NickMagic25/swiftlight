import Foundation
import MoonlightAppleVideo

/// Codecs implemented by the native engine (`mav_codec`).
@available(macOS 14, iOS 17, tvOS 17, *)
public enum Codec: Sendable, Equatable, CaseIterable {
    case av1, hevc, pyrowave
    var native: mav_codec {
        switch self {
        case .av1: MAV_CODEC_AV1
        case .hevc: MAV_CODEC_HEVC
        case .pyrowave: MAV_CODEC_PYROWAVE
        }
    }
}

/// A typed result. `busy`, `reentrantCall` and `closed` mean that nothing happened
/// and, except after a successful or failed close, the decoder remains usable.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct DecoderError: Error, Sendable, Equatable {
    public enum Code: Sendable, Equatable {
        /// `MAV_WOULD_BLOCK` from a control: another submit/control is running. Retry later.
        case busy
        /// Called from inside a decoder callback. Rejected before any state change.
        case reentrantCall
        /// The facade is closing or closed.
        case closed
        case invalidArgument, malformedInput, unsupported, needRandomAccess,
             decoderFailed, outOfMemory, timeout, apiUnavailable

        init(_ result: mav_result) {
            switch result {
            case MAV_WOULD_BLOCK: self = .busy
            case MAV_REENTRANT_CALL: self = .reentrantCall
            case MAV_CLOSED: self = .closed
            case MAV_INVALID_ARGUMENT: self = .invalidArgument
            case MAV_MALFORMED_INPUT: self = .malformedInput
            case MAV_UNSUPPORTED: self = .unsupported
            case MAV_NEED_RANDOM_ACCESS: self = .needRandomAccess
            case MAV_OUT_OF_MEMORY: self = .outOfMemory
            case MAV_TIMEOUT: self = .timeout
            case MAV_API_UNAVAILABLE: self = .apiUnavailable
            default: self = .decoderFailed
            }
        }
        /// The C ABI `mav_result` value, for privacy-safe diagnostics only.
        public var nativeResult: UInt32 {
            switch self {
            case .busy: MAV_WOULD_BLOCK.rawValue
            case .reentrantCall: MAV_REENTRANT_CALL.rawValue
            case .closed: MAV_CLOSED.rawValue
            case .invalidArgument: MAV_INVALID_ARGUMENT.rawValue
            case .malformedInput: MAV_MALFORMED_INPUT.rawValue
            case .unsupported: MAV_UNSUPPORTED.rawValue
            case .needRandomAccess: MAV_NEED_RANDOM_ACCESS.rawValue
            case .decoderFailed: MAV_DECODER_FAILED.rawValue
            case .outOfMemory: MAV_OUT_OF_MEMORY.rawValue
            case .timeout: MAV_TIMEOUT.rawValue
            case .apiUnavailable: MAV_API_UNAVAILABLE.rawValue
            }
        }
    }
    public enum Operation: Sendable, Equatable {
        case create, submit, waitForCapacity, drain, reset, close, metrics, capability, completion
    }
    public let code: Code
    public let operation: Operation
    /// Backend (VideoToolbox/Metal) status where the engine reported one; otherwise 0.
    public let backendStatus: Int32
    public init(_ code: Code, operation: Operation, backendStatus: Int32 = 0) {
        self.code = code; self.operation = operation; self.backendStatus = backendStatus
    }
    init(_ result: mav_result, operation: Operation, backendStatus: Int32 = 0) {
        self.init(Code(result), operation: operation, backendStatus: backendStatus)
    }
}

/// Submit's non-error outcomes. `wouldBlock` means capacity is full OR another
/// operation is running; the access unit was not consumed and may be retried.
@available(macOS 14, iOS 17, tvOS 17, *)
public enum Admission: Sendable, Equatable { case accepted, wouldBlock }

/// ISO/IEC 23091-2 color description mirroring `mav_color`. Absent fields carry
/// cleared validity flags rather than invented values.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct VideoColor: Sendable, Equatable {
    public var primaries: UInt16
    public var transfer: UInt16
    public var matrix: UInt16
    public var fullRange: Bool
    public var chromaLocation: UInt8
    /// 24 big-endian HEVC/SMPTE 2086 bytes, or empty when unavailable.
    public var mastering: [UInt8]
    /// 4 big-endian maxCLL/maxFALL bytes, or empty when unavailable.
    public var contentLight: [UInt8]
    public var hasColorDescription: Bool
    public var hasRange: Bool
    public var hasChromaLocation: Bool
    public init(primaries: UInt16 = 1, transfer: UInt16 = 1, matrix: UInt16 = 1, fullRange: Bool = false,
                chromaLocation: UInt8 = 0, mastering: [UInt8] = [], contentLight: [UInt8] = [],
                hasColorDescription: Bool = true, hasRange: Bool = true, hasChromaLocation: Bool = true) {
        self.primaries = primaries; self.transfer = transfer; self.matrix = matrix; self.fullRange = fullRange
        self.chromaLocation = chromaLocation; self.mastering = mastering; self.contentLight = contentLight
        self.hasColorDescription = hasColorDescription; self.hasRange = hasRange; self.hasChromaLocation = hasChromaLocation
    }
    public init(_ value: mav_color) {
        let described = value.valid & UInt32(MAV_COLOR_DESCRIPTION) != 0
        hasColorDescription = described; hasRange = value.valid & UInt32(MAV_COLOR_RANGE) != 0
        hasChromaLocation = value.valid & UInt32(MAV_COLOR_CHROMA_LOCATION) != 0
        primaries = described ? value.primaries : 1; transfer = described ? value.transfer : 1
        matrix = described ? value.matrix : 1; fullRange = value.valid & UInt32(MAV_COLOR_RANGE) != 0 && value.full_range != 0
        chromaLocation = hasChromaLocation ? value.chroma_location : 0
        var source = value
        mastering = value.valid & UInt32(MAV_COLOR_MASTERING) != 0 ? withUnsafeBytes(of: &source.mastering) { Array($0) } : []
        contentLight = value.valid & UInt32(MAV_COLOR_CONTENT_LIGHT) != 0 ? withUnsafeBytes(of: &source.content_light) { Array($0) } : []
    }
    public var native: mav_color {
        var value = mav_color()
        if hasChromaLocation { value.valid |= UInt32(MAV_COLOR_CHROMA_LOCATION) }
        if hasColorDescription { value.valid |= UInt32(MAV_COLOR_DESCRIPTION) }
        if hasRange { value.valid |= UInt32(MAV_COLOR_RANGE) }
        value.primaries = primaries; value.transfer = transfer; value.matrix = matrix
        value.full_range = fullRange ? 1 : 0; value.chroma_location = chromaLocation
        if mastering.count == 24 {
            value.valid |= UInt32(MAV_COLOR_MASTERING)
            withUnsafeMutableBytes(of: &value.mastering) { $0.copyBytes(from: mastering) }
        }
        if contentLight.count == 4 {
            value.valid |= UInt32(MAV_COLOR_CONTENT_LIGHT)
            withUnsafeMutableBytes(of: &value.content_light) { $0.copyBytes(from: contentLight) }
        }
        return value
    }
}

/// A rational media time (`mav_time`).
@available(macOS 14, iOS 17, tvOS 17, *)
public struct MediaTime: Sendable, Equatable {
    public var value: Int64
    public var timescale: Int32
    public init(value: Int64, timescale: Int32) { self.value = value; self.timescale = timescale }
    public static func nanoseconds(_ value: Int64) -> MediaTime { MediaTime(value: value, timescale: 1_000_000_000) }
    init?(_ native: mav_time) {
        guard native.valid != 0 else { return nil }
        value = native.value; timescale = native.timescale
    }
    static func native(_ time: MediaTime?) -> mav_time {
        guard let time else { return mav_time() }
        return mav_time(value: time.value, timescale: time.timescale, valid: 1)
    }
}

@available(macOS 14, iOS 17, tvOS 17, *)
public struct DecoderConfiguration: Sendable {
    public enum HardwarePolicy: Sendable { case required, preferred }
    public enum ChromaFormat: Sendable { case inferred, yuv420, yuv444 }
    public var codec: Codec
    /// Zero means "from the bitstream". A non-zero value must match it.
    public var width: Int = 0, height: Int = 0
    /// 0 (infer), 8 or 10.
    public var bitDepth: Int = 0
    public var chromaFormat: ChromaFormat = .inferred
    public var hardwarePolicy: HardwarePolicy = .required
    /// 1...64 accepted access units awaiting a terminal completion.
    public var maxFramesInFlight: Int = 2
    /// CoreVideo FourCC constraints; empty chooses the canonical format.
    public var pixelFormats: [OSType] = []
    public var realtime: Bool = true
    /// nil keeps the engine default. `true` is unsupported together with realtime.
    public var powerEfficiency: Bool? = nil
    /// 0 is the default; an optional diagnostic hint.
    public var threadCount: Int = 0
    public var fallbackColor: VideoColor? = nil
    public init(codec: Codec) { self.codec = codec }

    func native() throws(DecoderError) -> mav_config {
        var config = mav_config()
        mav_config_default(&config, codec.native)
        guard (0...65536).contains(width), (0...65536).contains(height), [0, 8, 10].contains(bitDepth),
              (1...64).contains(maxFramesInFlight), pixelFormats.count <= 8, threadCount >= 0,
              threadCount <= Int(UInt32.max) else { throw DecoderError(.invalidArgument, operation: .create) }
        config.width = UInt32(width); config.height = UInt32(height); config.bit_depth = UInt32(bitDepth)
        config.chroma_format = switch chromaFormat { case .inferred: 0; case .yuv420: 1; case .yuv444: 3 }
        config.hardware_policy = hardwarePolicy == .required ? MAV_HARDWARE_REQUIRED : MAV_HARDWARE_PREFERRED
        config.max_frames_in_flight = UInt32(maxFramesInFlight)
        withUnsafeMutableBytes(of: &config.pixel_formats) { raw in
            let slots = raw.bindMemory(to: UInt32.self)
            for (index, format) in pixelFormats.enumerated() { slots[index] = format }
        }
        config.pixel_format_count = UInt32(pixelFormats.count)
        config.realtime = realtime ? 1 : 0
        config.power_efficiency = powerEfficiency.map { $0 ? 1 : 0 } ?? -1
        config.thread_count = UInt32(threadCount)
        if let fallbackColor { config.fallback_color = fallbackColor.native }
        return config
    }
}

/// A PyroWave packet range in the flattened access unit (`mav_pyrowave_fragment`).
@available(macOS 14, iOS 17, tvOS 17, *)
public struct PyroWaveFragment: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case data, lost, recordStart }
    public var offset: UInt32, size: UInt32, kind: Kind
    public init(offset: UInt32, size: UInt32, kind: Kind) { self.offset = offset; self.size = size; self.kind = kind }
    var native: mav_pyrowave_fragment {
        let native: UInt32 = switch kind {
            case .data: UInt32(MAV_PYROWAVE_FRAGMENT_DATA)
            case .lost: UInt32(MAV_PYROWAVE_FRAGMENT_LOST)
            case .recordStart: UInt32(MAV_PYROWAVE_FRAGMENT_RECORD_START)
        }
        return mav_pyrowave_fragment(offset: offset, size: size, kind: native)
    }
}

/// One complete low-delay access unit. Bytes are borrowed only for the submit call;
/// the engine copies an accepted unit before returning.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct AccessUnit: Sendable {
    /// Ordered spans of the access unit. Any span boundaries are accepted.
    public var spans: [Data]
    public var frameID: UInt64
    public var presentationTime: MediaTime?
    public var decodeTime: MediaTime?
    public var duration: MediaTime?
    public var randomAccess: Bool = false
    public var discontinuity: Bool = false
    /// Out-of-band color; the bitstream and configuration fallback are merged by the engine.
    public var color: VideoColor? = nil
    /// `mav_monotonic_time_ns` domain values; nil is unavailable.
    public var scheduledArrivalNanoseconds: UInt64? = nil
    public var firstPacketNanoseconds: UInt64? = nil
    public var pyrowaveFragments: [PyroWaveFragment] = []
    public var pyrowaveCriticalPackets: UInt32 = 0
    public init(_ bytes: Data, frameID: UInt64, presentationTime: MediaTime? = nil) {
        self.init(spans: [bytes], frameID: frameID, presentationTime: presentationTime)
    }
    public init(spans: [Data], frameID: UInt64, presentationTime: MediaTime? = nil, decodeTime: MediaTime? = nil, duration: MediaTime? = nil) {
        self.spans = spans; self.frameID = frameID; self.presentationTime = presentationTime
        self.decodeTime = decodeTime; self.duration = duration
    }
}

/// Native completion-stage clock values (`mav_trace`), all in the
/// `mav_monotonic_time_ns` domain. nil means the stage's validity bit was clear.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct CompletionTiming: Sendable, Equatable {
    public var firstPacketNanoseconds: UInt64?
    public var scheduledArrivalNanoseconds: UInt64?
    /// Always recorded at admission; 0 only for synthetic values.
    public var admissionNanoseconds: UInt64
    public var preparationStartNanoseconds: UInt64?
    public var preparationEndNanoseconds: UInt64?
    /// First VideoToolbox submit / last return. Multi-sample completions span samples.
    public var vtSubmitNanoseconds: UInt64?
    public var vtReturnNanoseconds: UInt64?
    public var callbackNanoseconds: UInt64?
    public var handoffNanoseconds: UInt64
    public init(firstPacketNanoseconds: UInt64? = nil, scheduledArrivalNanoseconds: UInt64? = nil, admissionNanoseconds: UInt64 = 0,
                preparationStartNanoseconds: UInt64? = nil, preparationEndNanoseconds: UInt64? = nil,
                vtSubmitNanoseconds: UInt64? = nil, vtReturnNanoseconds: UInt64? = nil,
                callbackNanoseconds: UInt64? = nil, handoffNanoseconds: UInt64 = 0) {
        self.firstPacketNanoseconds = firstPacketNanoseconds; self.scheduledArrivalNanoseconds = scheduledArrivalNanoseconds
        self.admissionNanoseconds = admissionNanoseconds
        self.preparationStartNanoseconds = preparationStartNanoseconds; self.preparationEndNanoseconds = preparationEndNanoseconds
        self.vtSubmitNanoseconds = vtSubmitNanoseconds; self.vtReturnNanoseconds = vtReturnNanoseconds
        self.callbackNanoseconds = callbackNanoseconds; self.handoffNanoseconds = handoffNanoseconds
    }
    init(_ trace: mav_trace) {
        func value(_ flag: Int, _ field: UInt64) -> UInt64? { trace.valid & UInt32(flag) != 0 ? field : nil }
        firstPacketNanoseconds = value(MAV_TRACE_FIRST_PACKET, trace.first_packet_ns)
        scheduledArrivalNanoseconds = value(MAV_TRACE_ARRIVAL, trace.scheduled_arrival_ns)
        admissionNanoseconds = trace.admission_ns
        preparationStartNanoseconds = value(MAV_TRACE_PREPARATION, trace.preparation_start_ns)
        preparationEndNanoseconds = value(MAV_TRACE_PREPARATION, trace.preparation_end_ns)
        vtSubmitNanoseconds = value(MAV_TRACE_VT_SUBMIT, trace.vt_submit_ns)
        vtReturnNanoseconds = value(MAV_TRACE_VT_RETURN, trace.vt_return_ns)
        callbackNanoseconds = value(MAV_TRACE_CALLBACK, trace.callback_ns)
        handoffNanoseconds = trace.handoff_ns
    }
}

/// The optional ABI-2 codec-neutral backend stage tail (`mav_decode_trace`).
/// A completion whose tail is absent or partial reports `trace == nil`.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct DecodeTrace: Sendable, Equatable {
    public var backendStartNanoseconds: UInt64?
    public var backendSubmitNanoseconds: UInt64?
    public var backendReturnNanoseconds: UInt64?
    public var gpuCommitNanoseconds: UInt64?
    /// Calibrated Metal host times, present together with their uncertainty.
    public var gpuStartNanoseconds: UInt64?
    public var gpuEndNanoseconds: UInt64?
    public var gpuClockUncertaintyNanoseconds: UInt64?
    public init(backendStartNanoseconds: UInt64? = nil, backendSubmitNanoseconds: UInt64? = nil, backendReturnNanoseconds: UInt64? = nil,
                gpuCommitNanoseconds: UInt64? = nil, gpuStartNanoseconds: UInt64? = nil, gpuEndNanoseconds: UInt64? = nil,
                gpuClockUncertaintyNanoseconds: UInt64? = nil) {
        self.backendStartNanoseconds = backendStartNanoseconds; self.backendSubmitNanoseconds = backendSubmitNanoseconds
        self.backendReturnNanoseconds = backendReturnNanoseconds; self.gpuCommitNanoseconds = gpuCommitNanoseconds
        self.gpuStartNanoseconds = gpuStartNanoseconds; self.gpuEndNanoseconds = gpuEndNanoseconds
        self.gpuClockUncertaintyNanoseconds = gpuClockUncertaintyNanoseconds
    }
    init(_ trace: mav_decode_trace) {
        func value(_ flag: Int, _ field: UInt64) -> UInt64? { trace.valid & UInt32(flag) != 0 ? field : nil }
        backendStartNanoseconds = value(MAV_DECODE_TRACE_BACKEND_START, trace.backend_start_ns)
        backendSubmitNanoseconds = value(MAV_DECODE_TRACE_BACKEND_SUBMIT, trace.backend_submit_ns)
        backendReturnNanoseconds = value(MAV_DECODE_TRACE_BACKEND_RETURN, trace.backend_return_ns)
        gpuCommitNanoseconds = value(MAV_DECODE_TRACE_GPU_COMMIT, trace.gpu_commit_ns)
        gpuStartNanoseconds = value(MAV_DECODE_TRACE_GPU_EXECUTION, trace.gpu_start_ns)
        gpuEndNanoseconds = value(MAV_DECODE_TRACE_GPU_EXECUTION, trace.gpu_end_ns)
        gpuClockUncertaintyNanoseconds = value(MAV_DECODE_TRACE_GPU_EXECUTION, trace.gpu_clock_uncertainty_ns)
    }
}

/// Exactly one per accepted access unit. Values and `frame` are owned copies:
/// they remain valid after the callback, decoder reset and decoder destruction.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct DecodeCompletion: Sendable {
    public enum Status: Sendable, Equatable { case output, noDisplay, failed, dropped, cancelled }
    public let frameID: UInt64
    public let generation: UInt64
    public let status: Status
    /// Non-nil for failed completions and for drops that carry an engine result.
    public let error: DecoderError?
    /// Raw backend status (OSStatus for VideoToolbox), reported even when the
    /// engine result is OK. Diagnostic only; never an exported message.
    public let backendStatus: Int32
    /// The per-submit context, returned exactly once.
    public let context: (any Sendable)?
    /// Present exactly for `.output`; retained before the callback returned.
    public let frame: DecodedVideoFrame?
    public let presentationTime: MediaTime?
    public let duration: MediaTime?
    public let color: VideoColor
    public let width: Int, height: Int, bitDepth: Int
    public let pixelFormat: OSType
    public let hardwareAccelerated: Bool
    public let internalSamples: Int
    public let displayedOutputs: Int
    public let showExistingFrame: Bool
    public let timing: CompletionTiming
    /// nil when the completion's optional tail is absent or partial.
    public let trace: DecodeTrace?
}

/// Snapshot of `mav_metrics`.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct DecoderMetrics: Sendable, Equatable {
    public let generation: UInt64
    public let accepted: UInt64, completed: UInt64, displayed: UInt64
    public let noDisplay: UInt64, failed: UInt64, dropped: UInt64, cancelled: UInt64
    public let wouldBlock: UInt64, rejected: UInt64
    public let internalSamples: UInt64, compressedCopyCount: UInt64, compressedCopyBytes: UInt64
    public let outstanding: UInt64, peakOutstanding: UInt64, sessionCreations: UInt64, recoveries: UInt64
    public let hardwareAccelerated: Bool, hardwareValidated: Bool
    public let pixelFormat: OSType
    public let lastBackendStatus: Int32
    init(_ m: mav_metrics) {
        generation = m.generation; accepted = m.accepted; completed = m.completed; displayed = m.displayed
        noDisplay = m.no_display; failed = m.failed; dropped = m.dropped; cancelled = m.cancelled
        wouldBlock = m.would_block; rejected = m.rejected; internalSamples = m.internal_samples
        compressedCopyCount = m.compressed_copy_count; compressedCopyBytes = m.compressed_copy_bytes
        outstanding = m.outstanding; peakOutstanding = m.peak_outstanding
        sessionCreations = m.session_creations; recoveries = m.recoveries
        hardwareAccelerated = m.hardware_accelerated != 0; hardwareValidated = m.hardware_validated != 0
        pixelFormat = m.pixel_format; lastBackendStatus = m.last_backend_status
    }
}

/// Codec-level or representative-profile capability (`mav_capability`). Either
/// still requires actual hardware-validated output for a real stream.
@available(macOS 14, iOS 17, tvOS 17, *)
public struct Capability: Sendable, Equatable {
    public let apiAvailable: Bool
    public let hardwareDecodeCandidate: Bool
}

@available(macOS 14, iOS 17, tvOS 17, *)
public struct ProfileQuery: Sendable, Equatable {
    public var codec: Codec
    public var bitDepth: Int
    public var chromaFormat: DecoderConfiguration.ChromaFormat
    public init(codec: Codec, bitDepth: Int, chromaFormat: DecoderConfiguration.ChromaFormat) {
        self.codec = codec; self.bitDepth = bitDepth; self.chromaFormat = chromaFormat
    }
}
