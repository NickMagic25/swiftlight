import Foundation
import CStreamBridge
import SwiftlightCore
import MoonlightControllerCore

public struct TransportConfiguration: Sendable {
    public let address: String
    public let appVersion: String
    public let gfeVersion: String?
    public let rtspURL: String?
    public let serverCodecSupport: UInt32
    public let width, height, fps, bitrateKbps: Int
    public let supportedVideoFormats: UInt32
    public let inputKey: Data
    public let inputKeyID: UInt32
    public let hdr: Bool
    public let permissions: UInt32?
    public let displayRefreshHz: Double
    public let audioChannels: AudioChannelConfiguration
    public let audioOutput: AudioOutputMode
    /// Opt-in route-selection classes for this attempt (`RouteSelectionDiagnostics`).
    public let routeDiagnostics: Bool
    /// The order in which name resolution tests the host's addresses (`RouteSelectionPolicy`).
    public let routePolicy: RouteSelectionPolicy
    /// When set, every common-c socket of this stream is bound to this interface or fails.
    public let boundInterface: BoundInterface?
    /// How the app chose this endpoint; carried into route diagnostics only.
    public let routePreparation: RoutePreparation?
    public init(address: String, appVersion: String, gfeVersion: String? = nil, rtspURL: String?,
                serverCodecSupport: UInt32, width: Int, height: Int, fps: Int, bitrateKbps: Int,
                supportedVideoFormats: UInt32, inputKey: Data, inputKeyID: UInt32, hdr: Bool = false, permissions: UInt32? = nil, displayRefreshHz: Double = 0,
                audioChannels: AudioChannelConfiguration = .stereo, audioOutput: AudioOutputMode = .direct,
                routeDiagnostics: Bool = false, routePolicy: RouteSelectionPolicy = .systemOrder,
                boundInterface: BoundInterface? = nil, routePreparation: RoutePreparation? = nil) {
        self.address = address; self.appVersion = appVersion; self.gfeVersion = gfeVersion; self.rtspURL = rtspURL
        self.serverCodecSupport = serverCodecSupport; self.width = width; self.height = height; self.fps = fps
        self.bitrateKbps = bitrateKbps; self.supportedVideoFormats = supportedVideoFormats
        self.inputKey = inputKey; self.inputKeyID = inputKeyID; self.hdr = hdr
        self.permissions = permissions; self.displayRefreshHz = displayRefreshHz
        self.audioChannels = audioChannels
        self.audioOutput = audioChannels == .stereo ? .direct : audioOutput
        self.routeDiagnostics = routeDiagnostics
        self.routePolicy = routePolicy
        self.boundInterface = boundInterface
        self.routePreparation = routePreparation
    }
}

public struct VideoStreamDescription: Sendable {
    public let videoFormat: UInt32
    public let width, height, fps: Int
    public var isAV1: Bool { videoFormat & 0xF000 != 0 }
    public var isPyrowave: Bool { videoFormat & 0xF0000 != 0 }
    public var isYUV444: Bool { videoFormat & 0xACC04 != 0 }
    public var bitDepth: Int { videoFormat & 0xCAA00 != 0 ? 10 : 8 }
}

/// Payload boundaries are kept even for received data so record resynchronization
/// and the announced critical-packet prefix use the same packet index as the host.
public struct PyrowaveFragment: Sendable, Equatable {
    public enum Kind: UInt32, Sendable { case data = 0, lost = 1, recordStart = 2 }
    public let offset, length: UInt32
    public let kind: Kind
    public init(offset: UInt32, length: UInt32, kind: Kind) {
        self.offset = offset; self.length = length; self.kind = kind
    }
}

/// Host HDR control values captured with the decode unit. Chromaticities use
/// 1/50000 units; minimum luminance uses 1/10000 nit and other light values use nits.
/// Optional content/display values remain zero when the host omits them.
public struct TransportHDRMetadata: Sendable, Equatable {
    public let redX, redY, greenX, greenY, blueX, blueY, whiteX, whiteY: UInt16
    public let maxDisplayLuminance, minDisplayLuminance: UInt16
    public let maxContentLightLevel, maxFrameAverageLightLevel, maxFullFrameLuminance: UInt16
    public init(redX: UInt16, redY: UInt16, greenX: UInt16, greenY: UInt16, blueX: UInt16, blueY: UInt16,
                whiteX: UInt16, whiteY: UInt16, maxDisplayLuminance: UInt16, minDisplayLuminance: UInt16,
                maxContentLightLevel: UInt16, maxFrameAverageLightLevel: UInt16, maxFullFrameLuminance: UInt16) {
        self.redX = redX; self.redY = redY; self.greenX = greenX; self.greenY = greenY
        self.blueX = blueX; self.blueY = blueY; self.whiteX = whiteX; self.whiteY = whiteY
        self.maxDisplayLuminance = maxDisplayLuminance; self.minDisplayLuminance = minDisplayLuminance
        self.maxContentLightLevel = maxContentLightLevel; self.maxFrameAverageLightLevel = maxFrameAverageLightLevel
        self.maxFullFrameLuminance = maxFullFrameLuminance
    }
    init(_ raw: SFHDRMetadata) {
        redX = raw.red_x; redY = raw.red_y; greenX = raw.green_x; greenY = raw.green_y
        blueX = raw.blue_x; blueY = raw.blue_y; whiteX = raw.white_x; whiteY = raw.white_y
        maxDisplayLuminance = raw.max_display_luminance; minDisplayLuminance = raw.min_display_luminance
        maxContentLightLevel = raw.max_content_light_level; maxFrameAverageLightLevel = raw.max_frame_average_light_level
        maxFullFrameLuminance = raw.max_full_frame_luminance
    }
}

public struct CompressedVideoFrame: Sendable {
    public let data: Data
    public let frameID, receiveTimeUs, enqueueTimeUs, presentationTimeUs: UInt64
    public let rtpTimestamp: UInt32
    /// Exact CLOCK_UPTIME_RAW domain used by mav_monotonic_time_ns, rounded down by <1us.
    public let receiveUptimeNanoseconds, enqueueUptimeNanoseconds: UInt64
    public let lastRequiredPacketUptimeNanoseconds, fecReadyUptimeNanoseconds: UInt64
    public let queueOfferUptimeNanoseconds, handoffUptimeNanoseconds, payloadBytes: UInt64
    public let transportPartial: Bool
    /// Host capture/processing duration reported in 0.1 ms ticks. Repeated frames or
    /// hosts without this extension return nil, rather than a fabricated zero.
    public let hostProcessingLatencyMilliseconds: Double?
    public let isIDR: Bool
    public let pyrowaveFragments: [PyrowaveFragment]
    public let pyrowaveCriticalPackets: UInt16
    public let hdrActive: Bool
    public let hdrMetadata: TransportHDRMetadata?

    public init(data: Data, frameID: UInt64, receiveTimeUs: UInt64, enqueueTimeUs: UInt64,
                presentationTimeUs: UInt64, rtpTimestamp: UInt32,
                receiveUptimeNanoseconds: UInt64, enqueueUptimeNanoseconds: UInt64,
                hostProcessingLatencyMilliseconds: Double?, isIDR: Bool,
                pyrowaveFragments: [PyrowaveFragment] = [], pyrowaveCriticalPackets: UInt16 = 0,
                hdrActive: Bool = false, hdrMetadata: TransportHDRMetadata? = nil,
                lastRequiredPacketUptimeNanoseconds: UInt64 = 0, fecReadyUptimeNanoseconds: UInt64 = 0,
                queueOfferUptimeNanoseconds: UInt64 = 0, handoffUptimeNanoseconds: UInt64 = 0,
                payloadBytes: UInt64 = 0, transportPartial: Bool = false) {
        self.data = data; self.frameID = frameID; self.receiveTimeUs = receiveTimeUs
        self.enqueueTimeUs = enqueueTimeUs; self.presentationTimeUs = presentationTimeUs
        self.rtpTimestamp = rtpTimestamp; self.receiveUptimeNanoseconds = receiveUptimeNanoseconds
        self.enqueueUptimeNanoseconds = enqueueUptimeNanoseconds
        self.lastRequiredPacketUptimeNanoseconds = lastRequiredPacketUptimeNanoseconds
        self.fecReadyUptimeNanoseconds = fecReadyUptimeNanoseconds
        self.queueOfferUptimeNanoseconds = queueOfferUptimeNanoseconds
        self.handoffUptimeNanoseconds = handoffUptimeNanoseconds
        self.payloadBytes = payloadBytes; self.transportPartial = transportPartial
        self.hostProcessingLatencyMilliseconds = hostProcessingLatencyMilliseconds; self.isIDR = isIDR
        self.pyrowaveFragments = pyrowaveFragments; self.pyrowaveCriticalPackets = pyrowaveCriticalPackets
        self.hdrActive = hdrActive; self.hdrMetadata = hdrMetadata
    }
}

public enum TransportEvent: Sendable {
    case stage(String)
    case started
    case terminated(Int32)
    case failed(stage: String, code: Int32)
    case qualityPoor(Bool)
    case hdr(Bool)
    case audioFailure(Int32)
    case rumble(controller: UInt16, low: UInt16, high: UInt16)
    /// Trigger motors for one controller; zero for both stops them.
    case triggerRumble(controller: UInt16, left: UInt16, right: UInt16)
    /// The host's requested sensor rate for one controller; zero stops that sensor.
    case motionState(controller: UInt16, type: MotionSensor, rateHz: UInt16)
    /// Vibepollo extension: a Steam Controller output report (id first), 2...12 bytes.
    case steamHaptic(controller: UInt16, report: [UInt8])
    /// Vibepollo extension: a settings write, 0x87 with (id, lo, hi) triples or 0x8E with none.
    case steamSettings(controller: UInt16, command: UInt8, triples: [UInt8])
    /// The host's light color for one controller.
    case controllerLight(controller: UInt16, red: UInt8, green: UInt8, blue: UInt8)
    /// DualSense adaptive trigger effects for one controller: the host's validity flags
    /// (0x08 left, 0x04 right) and each trigger's effect type and 10-byte payload, as relayed.
    case adaptiveTriggers(controller: UInt16, flags: UInt8, leftType: UInt8, left: [UInt8], rightType: UInt8, right: [UInt8])
}

extension SteamControllerAttributes {
    var native: SFSteamControllerAttributes {
        var v = SFSteamControllerAttributes()
        v.transport = transport.rawValue
        var mask: UInt8 = 0
        func take(_ value: UInt32?, _ bit: UInt8) -> UInt32 { if let value { mask |= bit; return value }; return 0 }
        v.firmware_build_time = take(firmwareBuildTime, 0x01)
        v.bootloader_build_time = take(bootloaderBuildTime, 0x02)
        v.board_revision = take(boardRevision, 0x04)
        v.capabilities = take(capabilities, 0x08)
        v.radio_firmware_build_time = take(radioFirmwareBuildTime, 0x10)
        v.dongle_firmware_build_time = take(dongleFirmwareBuildTime, 0x20)
        func copy<T>(_ text: String, into field: inout T) {
            withUnsafeMutableBytes(of: &field) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                for (i, byte) in text.utf8.prefix(raw.count - 1).enumerated() { raw[i] = byte }
            }
        }
        if let buildID { copy(buildID, into: &v.build_id); mask |= 0x40 }
        // One validity bit covers both serials; an absent one is sent empty.
        if unitSerial != nil || boardSerial != nil {
            copy(unitSerial ?? "", into: &v.unit_serial); copy(boardSerial ?? "", into: &v.board_serial); mask |= 0x80
        }
        v.valid_mask = mask
        return v
    }
}

public enum NativeTouchAvailability: Sendable, Equatable {
    case supported, unsupported, denied, notStreaming
}

public enum TouchEventPhase: UInt8, Sendable, CaseIterable {
    case down = 0, move = 1, up = 2, cancel = 3
    var native: SFTouchEventPhase {
        switch self {
        case .down: SF_TOUCH_DOWN
        case .move: SF_TOUCH_MOVE
        case .up: SF_TOUCH_UP
        case .cancel: SF_TOUCH_CANCEL
        }
    }
}

public enum HostKeyboardShortcut: UInt8, Sendable, CaseIterable {
    case windows = 0, altTab = 1, altF4 = 2, backspace = 3, enter = 4
    var native: SFHostKeyboardShortcut {
        switch self {
        case .windows: SF_KEY_CHORD_WINDOWS
        case .altTab: SF_KEY_CHORD_ALT_TAB
        case .altF4: SF_KEY_CHORD_ALT_F4
        case .backspace: SF_KEY_CHORD_BACKSPACE
        case .enter: SF_KEY_CHORD_ENTER
        }
    }
}

/// Setup and video are synchronous admission calls, not UI callbacks. `video` returns
/// true only after MoonlightAppleVideo acquired its input; false requests an IDR.
/// Event callbacks must enqueue orchestration and never synchronously stop this transport.
public struct TransportCallbacks: Sendable {
    public let setup: @Sendable (VideoStreamDescription) -> Bool
    public let video: @Sendable (CompressedVideoFrame) -> Bool
    public let event: @Sendable (TransportEvent) -> Void
    public init(setup: @escaping @Sendable (VideoStreamDescription) -> Bool,
                video: @escaping @Sendable (CompressedVideoFrame) -> Bool,
                event: @escaping @Sendable (TransportEvent) -> Void) {
        self.setup = setup; self.video = video; self.event = event
    }
}

public enum TransportError: Error, LocalizedError {
    case invalidConfiguration
    case connectionFailed(Int32)
    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Invalid video or audio stream configuration, or input encryption key."
        case .connectionFailed(-20003): "The host's PyroWave bitstream revision is incompatible with this client. Update both to matching codec versions."
        case .connectionFailed(-20004): "The host does not support the selected PyroWave profile."
        case .connectionFailed(-20005): "The Ethernet connection changed before the stream could start. Try again."
        case .connectionFailed(let code): "Streaming connection failed (code \(code)). Check the host and network."
        }
    }
}

private final class CallbackOwner: Sendable {
    let callbacks: TransportCallbacks
    init(_ callbacks: TransportCallbacks) { self.callbacks = callbacks }
}

/// common-c has one global session. This owner serializes start/stop on `lifecycleQueue`;
/// the C API gates input and stop with a mutex. Each operation retains self until done.
/// `pointer` and `owner` are immutable; C shutdown joins media workers and retires event
/// callbacks before deinit releases owner. These invariants justify unchecked Sendable.
public final class StreamTransport: @unchecked Sendable {
    private let pointer: OpaquePointer
    private let owner: CallbackOwner
    private let routeDiagnosticsRequested: Bool
    private let routePreparation: RoutePreparation?
    private let lifecycleQueue = DispatchQueue(label: "net.swiftlight.transport.lifecycle", qos: .userInitiated)

    public static var launchQueryParameters: String { String(cString: sf_stream_launch_query()) }
    public static func surroundAudioInfo(for channels: AudioChannelConfiguration) -> UInt32 {
        sf_stream_surround_audio_info(Int32(channels.rawValue))
    }

    public init(configuration: TransportConfiguration, callbacks: TransportCallbacks) throws {
        let allowed: UInt32 = 0xFFF00
        let maximumBitrate = configuration.supportedVideoFormats & 0xF0000 != 0 ? 10_000_000 : 500_000
        guard configuration.inputKey.count == 16, !configuration.address.isEmpty,
              !configuration.appVersion.isEmpty, configuration.supportedVideoFormats != 0,
              configuration.supportedVideoFormats & ~allowed == 0,
              (16...16384).contains(configuration.width), (16...16384).contains(configuration.height),
              (1...1000).contains(configuration.fps), (500...maximumBitrate).contains(configuration.bitrateKbps)
        else { throw TransportError.invalidConfiguration }
        owner = CallbackOwner(callbacks)
        routeDiagnosticsRequested = configuration.routeDiagnostics
        routePreparation = configuration.routePreparation
        var c = SFStreamConfiguration()
        let address = strdup(configuration.address), version = strdup(configuration.appVersion)
        let gfe = configuration.gfeVersion.flatMap { strdup($0) }, rtsp = configuration.rtspURL.flatMap { strdup($0) }
        defer { free(address); free(version); free(gfe); free(rtsp) }
        c.address = UnsafePointer(address); c.app_version = UnsafePointer(version)
        c.gfe_version = UnsafePointer(gfe); c.rtsp_url = UnsafePointer(rtsp)
        c.server_codec_support = configuration.serverCodecSupport; c.video_formats = configuration.supportedVideoFormats
        c.width = Int32(configuration.width); c.height = Int32(configuration.height); c.fps = Int32(configuration.fps)
        c.has_permissions = configuration.permissions != nil; c.permissions = configuration.permissions ?? 0
        c.display_refresh_rate_x100 = configuration.displayRefreshHz.isFinite ? Int32(clamping: Int(max(0, min(1000, configuration.displayRefreshHz)) * 100)) : 0
        c.bitrate_kbps = Int32(configuration.bitrateKbps); c.input_key_id = configuration.inputKeyID; c.hdr = configuration.hdr
        c.audio_channels = Int32(configuration.audioChannels.rawValue)
        c.spatial_audio = configuration.audioOutput == .systemSpatial
        c.route_diagnostics = configuration.routeDiagnostics
        c.route_policy = configuration.routePolicy.native
        if let bound = configuration.boundInterface {
            c.bound_interface_index = bound.index
            withUnsafeMutableBytes(of: &c.bound_interface_name) { destination in
                let name = Array(bound.name.utf8)
                destination.copyBytes(from: name.prefix(destination.count - 1))
            }
        }
        _ = withUnsafeMutableBytes(of: &c.input_key) { destination in configuration.inputKey.copyBytes(to: destination) }
        var cCallbacks = SFStreamCallbacks()
        cCallbacks.setup = { context, raw in
            guard let context, let raw else { return -1 }
            let callbacks = Unmanaged<CallbackOwner>.fromOpaque(context).takeUnretainedValue().callbacks
            let d = raw.pointee
            return callbacks.setup(VideoStreamDescription(videoFormat: d.format, width: Int(d.width), height: Int(d.height), fps: Int(d.fps))) ? 0 : -1
        }
        cCallbacks.video = { context, raw in
            guard let context, let raw, let bytes = raw.pointee.bytes else { return -1 }
            let callbacks = Unmanaged<CallbackOwner>.fromOpaque(context).takeUnretainedValue().callbacks
            let f = raw.pointee
            let fragments = f.pyrowave_fragments.map { pointer in
                UnsafeBufferPointer(start: pointer, count: f.pyrowave_fragment_count).map {
                    PyrowaveFragment(offset: $0.offset, length: $0.length, kind: PyrowaveFragment.Kind(rawValue: $0.kind) ?? .lost)
                }
            } ?? []
            // Acquire a value-owned Data before leaving the callback. No borrowed C pointer
            // escapes; this is bounded to one 32MiB access unit plus decoder input capacity.
            let frame = CompressedVideoFrame(data: Data(bytes: bytes, count: f.length), frameID: f.frame_id,
                receiveTimeUs: f.receive_time_us, enqueueTimeUs: f.enqueue_time_us,
                presentationTimeUs: f.presentation_time_us, rtpTimestamp: f.rtp_timestamp, receiveUptimeNanoseconds: f.receive_uptime_ns,
                enqueueUptimeNanoseconds: f.enqueue_uptime_ns,
                hostProcessingLatencyMilliseconds: f.host_processing_latency_tenths_ms == 0 ? nil : Double(f.host_processing_latency_tenths_ms) / 10,
                isIDR: f.is_idr, pyrowaveFragments: fragments, pyrowaveCriticalPackets: f.pyrowave_critical_packets,
                hdrActive: f.hdr_active, hdrMetadata: f.hdr_metadata_valid ? TransportHDRMetadata(f.hdr_metadata) : nil,
                lastRequiredPacketUptimeNanoseconds: f.last_required_packet_uptime_ns,
                fecReadyUptimeNanoseconds: f.fec_ready_uptime_ns,
                queueOfferUptimeNanoseconds: f.queue_offer_uptime_ns, handoffUptimeNanoseconds: f.transport_handoff_uptime_ns,
                payloadBytes: f.payload_bytes, transportPartial: f.transport_partial)
            return callbacks.video(frame) ? 0 : -1
        }
        cCallbacks.event = { context, kind, a, b, c, message in
            guard let context else { return }
            let callback = Unmanaged<CallbackOwner>.fromOpaque(context).takeUnretainedValue().callbacks.event
            if let event = StreamTransport.event(kind: kind, a: a, b: b, c: c, message: message.map(String.init(cString:))) {
                callback(event)
            }
        }
        cCallbacks.payload = { context, kind, controller, command, bytes, length in
            guard let context, let bytes, length <= 27 else { return }
            let callback = Unmanaged<CallbackOwner>.fromOpaque(context).takeUnretainedValue().callbacks.event
            let copy = Array(UnsafeBufferPointer(start: bytes, count: length))
            if let event = StreamTransport.payloadEvent(kind: kind, controller: controller, command: command, bytes: copy) {
                callback(event)
            }
        }
        guard let stream = sf_stream_create(&c, cCallbacks, Unmanaged.passUnretained(owner).toOpaque())
        else { throw TransportError.invalidConfiguration }
        pointer = stream
    }

    deinit { sf_stream_destroy(pointer) }

    public func start() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lifecycleQueue.async { [self] in
                    let code = sf_stream_start(pointer)
                    if code == 0 { continuation.resume() }
                    else if code == -20002 { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume(throwing: TransportError.connectionFailed(code)) }
                }
            }
        } onCancel: { self.cancelStart() }
    }

    public func cancelStart() { sf_stream_cancel_start(pointer) }

    /// Close decoder admission before awaiting this method so a capacity-blocked pull
    /// callback can finish. Drain/destroy the decoder only after this join returns.
    public func stop() async {
        cancelStart()
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [self] in sf_stream_stop(pointer); continuation.resume() }
        }
    }
    public var diagnostics: TransportDiagnostics? {
        var value = SFTransportDiagnostics()
        guard sf_stream_diagnostics(pointer, &value) else { return nil }
        let local = withUnsafeBytes(of: &value.local_address) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        let interface = withUnsafeBytes(of: &value.interface_name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        return TransportDiagnostics(rttMilliseconds: value.rtt_available ? value.rtt_ms : nil,
            rttVarianceMilliseconds: value.rtt_available ? value.rtt_variance_ms : nil,
            pendingVideoFrames: Int(value.pending_video_frames), pendingAudioMilliseconds: Int(value.pending_audio_ms),
            audioQueuedFrames: value.audio_queued_frames, audioUnderrunFrames: value.audio_underrun_frames,
            audioOverrunFrames: value.audio_overrun_frames, localAddress: local, interfaceName: interface,
            video: VideoTransportStatistics(value.video))
    }
    /// nil unless the configuration opted in. Each read is a snapshot: `.inProgress` while
    /// an opted-in start runs with nothing captured yet, `.unavailable` when no start entered
    /// common-c, and the record once captured. A failure before streaming is captured before
    /// it is reported, so a report finalized on that failure carries the record.
    public var routeSelection: RouteSelectionDiagnostics? {
        guard routeDiagnosticsRequested else { return nil }
        var value = SFRouteDiagnostics()
        let state = sf_stream_route_diagnostics(pointer, &value)
        var diagnostics = RouteSelectionDiagnostics.snapshot(state: state, record: value)
        diagnostics.boundInterface = boundInterfaceStatus
        diagnostics.preparation = routePreparation
        return diagnostics
    }
    /// The interface binding of this stream's connection, as of its start's return and
    /// again after its connection stopped. Classes and counts only.
    public var boundInterfaceStatus: BoundInterfaceStatus {
        var raw = SFBoundInterfaceStatus()
        sf_stream_bound_interface_status(pointer, &raw)
        return BoundInterfaceStatus(raw)
    }
    public func requestKeyFrame() { sf_stream_request_idr(pointer) }
    /// Releases held input and neutralizes attached controllers. Returns false while a gyro zero
    /// the input queue rejected is still owed (the next release retries it).
    @discardableResult public func releaseAllInputs() -> Bool { sf_stream_release_inputs(pointer) == 0 }
    public var nativeTouchAvailability: NativeTouchAvailability {
        switch sf_stream_native_touch_availability(pointer) {
        case SF_NATIVE_TOUCH_SUPPORTED: .supported
        case SF_NATIVE_TOUCH_UNSUPPORTED: .unsupported
        case SF_NATIVE_TOUCH_DENIED: .denied
        default: .notStreaming
        }
    }
    /// Coordinates and pressure are normalized; pressure 0 means unknown.
    /// A nonzero result rejects the event. Input cleanup cancels all accepted
    /// contacts, including contacts whose terminal enqueue previously failed.
    @discardableResult
    public func touch(event: TouchEventPhase, id: UInt32, x: Float, y: Float, pressure: Float = 0) -> Int32 {
        sf_stream_touch(pointer, event.native, id, x, y, pressure)
    }
    public func mouseMove(dx: Int16, dy: Int16) { _ = sf_stream_mouse_move(pointer, dx, dy) }
    public func mousePosition(x: Int16, y: Int16, width: Int16, height: Int16) { _ = sf_stream_mouse_position(pointer, x, y, width, height) }
    public func mouseButton(_ button: Int, pressed: Bool) { _ = sf_stream_mouse_button(pointer, Int32(clamping: button), pressed) }
    public func key(_ virtualKey: UInt16, pressed: Bool, modifiers: UInt8 = 0) { _ = sf_stream_key(pointer, virtualKey, pressed, modifiers) }
    public static let maximumTextBytes = Int(SF_MAX_UTF8_TEXT_BYTES)
    /// Sends committed Unicode text, bounded to 4096 UTF-8 bytes per call.
    /// A success confirms queue admission, rather than host text insertion.
    @discardableResult
    public func sendText(_ text: String) -> Int32 {
        // Copy at most one byte beyond the native bound, so an oversized paste
        // is rejected without allocating an unbounded intermediate payload.
        let bytes = Array(text.utf8.prefix(Self.maximumTextBytes + 1))
        return bytes.withUnsafeBytes { buffer in
            sf_stream_text(pointer, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count)
        }
    }
    @discardableResult
    public func keyStroke(_ virtualKey: UInt16, modifiers: UInt8 = 0) -> Int32 {
        sf_stream_key_stroke(pointer, virtualKey, modifiers)
    }
    /// Sends a complete host key gesture without releasing physically held modifiers.
    @discardableResult
    public func keyChord(_ shortcut: HostKeyboardShortcut) -> Int32 {
        sf_stream_key_chord(pointer, shortcut.native)
    }
    public func scroll(vertical: Int16, horizontal: Int16 = 0) { _ = sf_stream_scroll(pointer, vertical, horizontal) }
    public var controllerInputAvailable: Bool { sf_stream_controller_available(pointer) }

    /// A controller call's queue admission. 0 is accepted; 2 is common-c's full input queue
    /// (`LBQ_BOUND_EXCEEDED`), worth retrying; -2 (no input permission) and -5501
    /// (`LI_ERR_UNSUPPORTED`, the host lacks the extension) will not succeed later; anything
    /// else (no stream, invalid arguments) failed.
    public static func controllerDelivery(_ status: Int32) -> ControllerDelivery {
        switch status {
        case 0: .accepted
        case 2: .blocked
        case -2, -5501: .unsupported
        default: .failed
        }
    }

    public func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> ControllerDelivery {
        Self.controllerDelivery(sf_stream_controller_arrival(pointer, index, activeMask, type, buttons, capabilities))
    }

    public func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> ControllerDelivery {
        Self.controllerDelivery(sf_stream_controller_touch(pointer, index, phase, pad, finger, x, y, pressure))
    }

    @discardableResult
    public func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                           leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) -> ControllerDelivery {
        Self.controllerDelivery(sf_stream_controller(pointer, index, activeMask, buttons, leftTrigger, rightTrigger, leftX, leftY, rightX, rightY))
    }

    /// Accelerometer in m/s² including gravity; gyroscope in degrees per second.
    @discardableResult
    public func controllerMotion(index: UInt8, sensor: MotionSensor, x: Float, y: Float, z: Float) -> ControllerDelivery {
        Self.controllerDelivery(sf_stream_controller_motion(pointer, index, sensor.rawValue, x, y, z))
    }

    /// `percent` is 0...100, or nil when unknown.
    @discardableResult
    public func controllerBattery(index: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery {
        Self.controllerDelivery(sf_stream_controller_battery(pointer, index, state.rawValue, percent.map { min($0, 100) } ?? 0xFF))
    }

    @discardableResult
    public func steamControllerAttributes(index: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery {
        var native = attributes.native
        return Self.controllerDelivery(sf_stream_controller_steam_attributes(pointer, index, &native))
    }
}

/// Read at a low rate outside real-time callbacks. `interfaceName` is matched to the
/// actual bound video socket address; it is not inferred from a global path monitor.
public struct TransportDiagnostics: Sendable {
    /// ENet smoothed RTT and its smoothed mean absolute deviation, both in ms.
    /// The historical variance name does not mean squared variance or video jitter.
    public let rttMilliseconds, rttVarianceMilliseconds: UInt32?
    public let pendingVideoFrames, pendingAudioMilliseconds: Int
    public let audioQueuedFrames, audioUnderrunFrames, audioOverrunFrames: UInt64
    public let localAddress, interfaceName: String
    public let video: VideoTransportStatistics
}

/// The most recent 1024 valid measurements of this kind; absent values do not
/// enter the window. These summaries are not averages over the entire session.
public struct TimingSummary: Sendable, Equatable {
    public let sampleCount: UInt64
    public let minimumMilliseconds, maximumMilliseconds, averageMilliseconds: Double
    init?(_ raw: SFTimingSummary) {
        guard raw.sample_count > 0 else { return nil }
        sampleCount = raw.sample_count
        minimumMilliseconds = Double(raw.minimum_us) / 1000
        maximumMilliseconds = Double(raw.maximum_us) / 1000
        averageMilliseconds = Double(raw.total_us) / Double(raw.sample_count) / 1000
    }
}

/// Cumulative values for this connection. Derive interval rates using counter
/// deltas and the sampling clock; FPS is not the requested stream frame rate.
public struct VideoTransportStatistics: Sendable {
    /// Complete RTP frames, including FEC recovery, before depacketizer filtering.
    public let receivedFrames: UInt64
    /// RTP frames with unrepaired packet loss, missing FEC blocks, or entirely
    /// missing frames. Includes delivered partial PyroWave frames; excludes local
    /// decoder queue overflow, IDR/recovery filtering, and speculation.
    public let networkLostFrames: UInt64
    public var totalFrames: UInt64 { receivedFrames + networkLostFrames }
    /// Acquired decode units and compressed payload bytes; excludes RTP/FEC overhead.
    public let acquiredFrames, acquiredBytes: UInt64
    /// Independent PyroWave decode units skipped locally before admission when
    /// a newer complete unit is already queued. Separate from network loss.
    public let compressedStaleSkips: UInt64
    public let firstReceiveUptimeNanoseconds, lastReceiveUptimeNanoseconds: UInt64?
    public let hostProcessingLatency, reassemblyTime: TimingSummary?
    /// EWMA /16 of |first-packet interarrival minus RTP timestamp interval|.
    /// Includes host capture/encode pacing; not a one-way network delay measurement.
    public let frameArrivalJitterMilliseconds: Double?
    public let frameArrivalSampleCount: UInt64
    init(_ raw: SFVideoTransportStatistics) {
        receivedFrames = raw.received_frames; networkLostFrames = raw.network_lost_frames
        acquiredFrames = raw.acquired_frames; acquiredBytes = raw.acquired_bytes
        compressedStaleSkips = raw.compressed_stale_skips
        firstReceiveUptimeNanoseconds = raw.first_receive_uptime_ns == 0 ? nil : raw.first_receive_uptime_ns
        lastReceiveUptimeNanoseconds = raw.last_receive_uptime_ns == 0 ? nil : raw.last_receive_uptime_ns
        hostProcessingLatency = TimingSummary(raw.host_processing_latency)
        reassemblyTime = TimingSummary(raw.reassembly_time)
        frameArrivalSampleCount = raw.frame_arrival_sample_count
        frameArrivalJitterMilliseconds = raw.frame_arrival_sample_count == 0 ? nil : raw.frame_arrival_jitter_us / 1000
    }
}

extension StreamTransport {
    /// Decodes one bridge event (`SF_*` with its three integer arguments and optional message).
    /// Unknown kinds and out-of-range values decode to nil.
    static func event(kind: Int32, a: Int32, b: Int32, c: Int32, message: String?) -> TransportEvent? {
        switch kind {
        case Int32(SF_STAGE): return .stage(message ?? "Connecting")
        case Int32(SF_STARTED): return .started
        case Int32(SF_TERMINATED): return .terminated(a)
        case Int32(SF_FAILED): return .failed(stage: message ?? "Connection", code: b)
        case Int32(SF_QUALITY): return .qualityPoor(a != 0)
        case Int32(SF_HDR): return .hdr(a != 0)
        case Int32(SF_AUDIO_ERROR): return .audioFailure(a)
        case Int32(SF_RUMBLE): return .rumble(controller: UInt16(clamping: a), low: UInt16(clamping: b), high: UInt16(clamping: c))
        case Int32(SF_RUMBLE_TRIGGERS):
            return .triggerRumble(controller: UInt16(clamping: a), left: UInt16(clamping: b), right: UInt16(clamping: c))
        case Int32(SF_MOTION_STATE):
            guard let sensor = MotionSensor(rawValue: UInt8(truncatingIfNeeded: b)), (0...0xFFFF).contains(c) else { return nil }
            return .motionState(controller: UInt16(clamping: a), type: sensor, rateHz: UInt16(c))
        case Int32(SF_CONTROLLER_LED):
            guard (0...0xFFFFFF).contains(b) else { return nil }
            return .controllerLight(controller: UInt16(clamping: a), red: UInt8(b >> 16), green: UInt8((b >> 8) & 0xFF), blue: UInt8(b & 0xFF))
        default: return nil
        }
    }

    /// Decodes one bridge payload event (a borrowed byte copy). Unknown kinds and lengths
    /// other than the event's own decode to nil.
    static func payloadEvent(kind: Int32, controller: Int32, command: Int32, bytes: [UInt8]) -> TransportEvent? {
        let index = UInt16(clamping: controller), command = UInt8(truncatingIfNeeded: command)
        switch kind {
        case Int32(SF_STEAM_HAPTIC): return .steamHaptic(controller: index, report: bytes)
        case Int32(SF_STEAM_SETTINGS): return .steamSettings(controller: index, command: command, triples: bytes)
        case Int32(SF_ADAPTIVE_TRIGGERS):
            guard bytes.count == 22 else { return nil }
            return .adaptiveTriggers(controller: index, flags: command, leftType: bytes[0], left: Array(bytes[1...10]),
                                     rightType: bytes[11], right: Array(bytes[12...21]))
        default: return nil
        }
    }
}
