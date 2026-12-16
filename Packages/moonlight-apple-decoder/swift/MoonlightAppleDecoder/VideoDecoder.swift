import Foundation
import CoreVideo
import os
import MoonlightAppleVideo

/// Idiomatic Swift facade over the `mav_*` C ABI 2 engine.
///
/// Lifetime and synchronization contract:
/// - Any thread may call any method. A facade-owned *handle gate* pins the native
///   handle for each call; no lock is ever held across a C call or user callback.
/// - Completions are exactly once per accepted access unit and may run inline,
///   before `submit` returns, on engine/backend threads. Outputs are retained
///   before the callback returns and remain valid after reset or close.
/// - From inside a decoder callback, `submit`, `waitForCapacity`, `drain`, `reset`
///   and `close` throw `.reentrantCall` without any state change. `metrics()` is
///   callback-safe and returns nil once closing. The guard is per thread and
///   process-wide, like the C engine's: calling decoder B from inside decoder A's
///   callback (and creating a decoder there) also throws `.reentrantCall`.
/// - `close()` joins other in-flight facade calls, then destroys the native decoder.
///   It may block, like the C destroy. Prefer calling it explicitly.
/// - Dropping the last reference without `close()` retires the decoder: on a normal
///   thread synchronously; inside a decoder callback on a facade retirement queue
///   after that callback returns. Completions for accepted work are still delivered
///   to `onCompletion` after abandonment; only successful native retirement (or a
///   successful explicit close) is a no-late-callback barrier. Deferred retirements
///   share one facade queue that waits for the requesting callback to return, so a
///   user callback that never returns stalls every later deferred retirement.
/// - Swift `Task` cancellation does not cancel decode work. There is no pause/stop.
@available(macOS 14, iOS 17, tvOS 17, *)
public final class VideoDecoder: Sendable {
    let core: DecoderCore

    public convenience init(_ configuration: DecoderConfiguration,
                            onCompletion: @escaping @Sendable (DecodeCompletion) -> Void,
                            onCapacityAvailable: (@Sendable () -> Void)? = nil) throws(DecoderError) {
        try self.init(configuration, engine: .production, onCompletion: onCompletion, onCapacityAvailable: onCapacityAvailable)
    }

    init(_ configuration: DecoderConfiguration, engine: NativeEngine,
         onCompletion: @escaping @Sendable (DecodeCompletion) -> Void,
         onCapacityAvailable: (@Sendable () -> Void)?) throws(DecoderError) {
        if CallbackDepth.current > 0 { throw DecoderError(.reentrantCall, operation: .create) }
        var config = try configuration.native()
        let core = DecoderCore(engine: engine, codec: configuration.codec, onCompletion: onCompletion, onCapacity: onCapacityAvailable)
        config.completion = facadeCompletionTrampoline
        config.capacity_available = onCapacityAvailable == nil ? nil : facadeCapacityTrampoline
        // The engine's context is a strong reference, balanced only after native retirement.
        let context = Unmanaged.passRetained(core)
        config.context = context.toOpaque()
        var handle: OpaquePointer?
        let result = engine.create(&config, &handle)
        guard result == MAV_OK, let handle else { context.release(); throw DecoderError(result, operation: .create) }
        core.attach(handle)
        self.core = core
    }

    deinit { core.abandon() }

    /// Submits one complete access unit. `.wouldBlock` consumed nothing. A thrown
    /// error is a synchronous rejection that consumed nothing; `context` is dropped.
    public func submit(_ unit: AccessUnit, context: (any Sendable)? = nil) throws(DecoderError) -> Admission {
        try core.submit(unit, context: context)
    }

    /// Waits for admission capacity in bounded slices. `true` when capacity was
    /// observed (not a reservation), `false` on timeout. A concurrent close makes
    /// this throw `.closed` promptly.
    ///
    /// `timeout` is converted totally (it never traps): zero or negative polls once;
    /// a positive value is truncated to whole nanoseconds; a value of `UInt64.max`
    /// nanoseconds or more (about 584 years, including `.seconds(Int64.max)`) waits
    /// indefinitely, as the C ABI's `UINT64_MAX` does.
    public func waitForCapacity(timeout: Duration) throws(DecoderError) -> Bool {
        try core.waitForCapacity(timeout: timeout)
    }

    /// Completes accepted work. `.busy`, `.reentrantCall` and `.closed`: not drained.
    public func drain() throws(DecoderError) { try core.control(.drain) }

    /// Cancels pending work in a new generation; the next unit must be a random-access
    /// point. `.busy`, `.reentrantCall` and `.closed`: NOT reset, generation unchanged.
    public func reset() throws(DecoderError) { try core.control(.reset) }

    /// Destroys the native decoder after joining other facade calls.
    /// - Returns normally: decoder gone, no later callback.
    /// - `.busy` / `.reentrantCall`: nothing happened; the decoder stays open.
    /// - `.closed`: already closing/closed (including a competing close).
    /// - any other error: the decoder is gone (C rule) and the error is reported.
    public func close() throws(DecoderError) {
        if CallbackDepth.current > 0 { throw DecoderError(.reentrantCall, operation: .close) }
        try core.close()
    }

    /// Callback-safe snapshot; nil once closing.
    public func metrics() -> DecoderMetrics? { core.metrics() }

    public static func capability(for codec: Codec) -> Capability { capability(for: codec, engine: .production) }

    static func capability(for codec: Codec, engine: NativeEngine) -> Capability {
        var value = mav_capability()
        value.struct_size = UInt32(MemoryLayout<mav_capability>.size); value.version = UInt32(MAV_ABI_VERSION)
        guard engine.capability(codec.native, &value) == MAV_OK else { return Capability(apiAvailable: false, hardwareDecodeCandidate: false) }
        return Capability(apiAvailable: value.api_available != 0, hardwareDecodeCandidate: value.hardware_decode_candidate != 0)
    }

    /// Blocks while a short-lived hardware decoder checks one representative unit.
    /// Call off the main thread and never from a decoder callback.
    public static func profileCapability(_ query: ProfileQuery) throws(DecoderError) -> Capability {
        try profileCapability(query, engine: .production)
    }

    static func profileCapability(_ query: ProfileQuery, engine: NativeEngine) throws(DecoderError) -> Capability {
        if CallbackDepth.current > 0 { throw DecoderError(.reentrantCall, operation: .capability) }
        var value = mav_capability()
        value.struct_size = UInt32(MemoryLayout<mav_capability>.size); value.version = UInt32(MAV_ABI_VERSION)
        let chroma: UInt32 = switch query.chromaFormat { case .inferred: 0; case .yuv420: 1; case .yuv444: 3 }
        guard query.bitDepth >= 0, query.bitDepth <= 64 else { throw DecoderError(.invalidArgument, operation: .capability) }
        let result = engine.profileCapability(query.codec.native, UInt32(query.bitDepth), chroma, &value)
        guard result == MAV_OK else { throw DecoderError(result, operation: .capability) }
        return Capability(apiAvailable: value.api_available != 0, hardwareDecodeCandidate: value.hardware_decode_candidate != 0)
    }

    /// The engine clock used by completion timing (`mav_monotonic_time_ns`).
    public static var monotonicNanoseconds: UInt64 { mav_monotonic_time_ns() }

    /// Abandoned decoders whose native retirement kept reporting busy past the
    /// bounded retry budget and were intentionally leaked (never freed, never dangling).
    public static var abandonedLeakCount: Int { Retirement.shared.leakCount }
}

// MARK: - Callback depth (facade-wide, like the engine's thread-local)

@available(macOS 14, iOS 17, tvOS 17, *)
enum CallbackDepth {
    static let key: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, nil) == 0, "pthread_key_create failed")
        return key
    }()
    static var current: Int { Int(bitPattern: pthread_getspecific(key)) }
    static func run<T>(_ body: () -> T) -> T {
        let previous = current
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: previous + 1))
        defer { pthread_setspecific(key, UnsafeRawPointer(bitPattern: previous)) }
        return body()
    }
}

/// Per-submit context; consumed exactly once by the terminal completion, or
/// released by submit on synchronous rejection.
final class ContextBox: @unchecked Sendable {
    let value: (any Sendable)?
    init(_ value: (any Sendable)?) { self.value = value }
}

// MARK: - Retained core and handle gate

@available(macOS 14, iOS 17, tvOS 17, *)
final class DecoderCore: @unchecked Sendable {
    // Synchronization: every mutable field below is guarded by `gate`. The lock is
    // held only around state transitions, never across a C call or user closure.
    enum State { case open, closing, closed }
    enum Control { case drain, reset }
    let engine: NativeEngine
    let codec: Codec
    let onCompletion: @Sendable (DecodeCompletion) -> Void
    let onCapacity: (@Sendable () -> Void)?
    private let gate = NSCondition()
    private var state = State.open
    private var pins = 0
    private var handle: OpaquePointer?
    private var abandoned = false
    private var activeCallbacks = 0

    init(engine: NativeEngine, codec: Codec, onCompletion: @escaping @Sendable (DecodeCompletion) -> Void,
         onCapacity: (@Sendable () -> Void)?) {
        self.engine = engine; self.codec = codec; self.onCompletion = onCompletion; self.onCapacity = onCapacity
    }

    func attach(_ handle: OpaquePointer) { gate.lock(); self.handle = handle; gate.unlock() }

    var isAbandoned: Bool { gate.lock(); defer { gate.unlock() }; return abandoned }
    var isOpen: Bool { gate.lock(); defer { gate.unlock() }; return state == .open }

    private func pin(_ operation: DecoderError.Operation) throws(DecoderError) -> OpaquePointer {
        gate.lock(); defer { gate.unlock() }
        guard state == .open, let handle else { throw DecoderError(.closed, operation: operation) }
        pins += 1
        return handle
    }
    private func unpin() {
        gate.lock(); pins -= 1; if state == .closing { gate.broadcast() }; gate.unlock()
    }

    func submit(_ unit: AccessUnit, context: (any Sendable)?) throws(DecoderError) -> Admission {
        // Reentrancy is checked before any pin, state transition or wait.
        if CallbackDepth.current > 0 { throw DecoderError(.reentrantCall, operation: .submit) }
        guard !unit.spans.isEmpty else { throw DecoderError(.invalidArgument, operation: .submit) }
        let handle = try pin(.submit)
        defer { unpin() }
        let box = Unmanaged.passRetained(ContextBox(context))
        let fragments = unit.pyrowaveFragments.map(\.native)
        let result = withSpans(unit.spans) { spans in
            fragments.withUnsafeBufferPointer { fragmentBuffer in
                var native = mav_access_unit()
                mav_access_unit_default(&native, codec.native)
                native.spans = spans.baseAddress; native.span_count = spans.count
                native.frame_id = unit.frameID; native.caller_context = box.toOpaque()
                native.pts = MediaTime.native(unit.presentationTime); native.dts = MediaTime.native(unit.decodeTime)
                native.duration = MediaTime.native(unit.duration)
                native.flags = (unit.randomAccess ? UInt32(MAV_INPUT_RANDOM_ACCESS) : 0) |
                    (unit.discontinuity ? UInt32(MAV_INPUT_DISCONTINUITY) : 0)
                if let color = unit.color { native.color = color.native }
                native.scheduled_arrival_ns = unit.scheduledArrivalNanoseconds ?? 0
                native.first_packet_ns = unit.firstPacketNanoseconds ?? 0
                native.pyrowave_fragments = fragmentBuffer.isEmpty ? nil : fragmentBuffer.baseAddress
                native.pyrowave_fragment_count = fragmentBuffer.count
                native.pyrowave_critical_packets = unit.pyrowaveCriticalPackets
                return engine.submit(handle, &native)
            }
        }
        switch result {
        case MAV_OK: return .accepted
        case MAV_WOULD_BLOCK: box.release(); return .wouldBlock
        default: box.release(); throw DecoderError(result, operation: .submit)
        }
    }

    /// Total `Duration` to C wait conversion: `<= 0` -> 0 (poll), whole nanoseconds
    /// otherwise (sub-nanosecond remainder truncated, as before), saturating at
    /// `UInt64.max` (the C ABI's indefinite wait) instead of overflowing.
    ///
    /// The range checks use `Duration` comparison, which is exact on its 128-bit attosecond
    /// value. `Duration.components` traps when the whole seconds do not fit in `Int64`, so it
    /// is read only after the value is known to lie strictly between zero and the boundary.
    static func waitNanoseconds(_ timeout: Duration) -> UInt64 {
        guard timeout > .zero else { return 0 }
        guard timeout < indefiniteWaitBoundary else { return .max }
        // 0 < timeout < UInt64.max ns: seconds <= 18_446_744_073, so neither the conversion
        // nor the arithmetic below can overflow, and the sum is below UInt64.max.
        let (seconds, attoseconds) = timeout.components
        return UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000)
    }

    /// `UInt64.max` nanoseconds (18_446_744_073 s + 709_551_615 ns), the C ABI's indefinite wait.
    static let indefiniteWaitBoundary = Duration(secondsComponent: 18_446_744_073,
                                                 attosecondsComponent: 709_551_615_000_000_000)

    func waitForCapacity(timeout: Duration) throws(DecoderError) -> Bool {
        if CallbackDepth.current > 0 { throw DecoderError(.reentrantCall, operation: .waitForCapacity) }
        let handle = try pin(.waitForCapacity)
        defer { unpin() }
        let total = Self.waitNanoseconds(timeout)
        let start = DispatchTime.now().uptimeNanoseconds
        let slice: UInt64 = 10_000_000
        while true {
            let elapsed = DispatchTime.now().uptimeNanoseconds &- start
            let remaining = total == .max ? .max : total > elapsed ? total - elapsed : 0
            let result = engine.waitForCapacity(handle, min(remaining, slice))
            switch result {
            case MAV_OK: return true
            case MAV_TIMEOUT:
                if remaining <= slice { return false }
                // Re-check between slices so a close is never blocked by a waiter.
                if !isOpen { throw DecoderError(.closed, operation: .waitForCapacity) }
            default: throw DecoderError(result, operation: .waitForCapacity)
            }
        }
    }

    func control(_ control: Control) throws(DecoderError) {
        let operation: DecoderError.Operation = control == .drain ? .drain : .reset
        if CallbackDepth.current > 0 { throw DecoderError(.reentrantCall, operation: operation) }
        let handle = try pin(operation)
        defer { unpin() }
        let result = control == .drain ? engine.drain(handle) : engine.reset(handle)
        guard result == MAV_OK else { throw DecoderError(result, operation: operation) }
    }

    func metrics() -> DecoderMetrics? {
        guard let handle = try? pin(.metrics) else { return nil }
        defer { unpin() }
        var value = mav_metrics()
        value.struct_size = UInt32(MemoryLayout<mav_metrics>.size); value.version = UInt32(MAV_ABI_VERSION)
        guard engine.metrics(handle, &value) == MAV_OK else { return nil }
        return DecoderMetrics(value)
    }

    enum RetireOutcome { case retired, busy, alreadyClosed }

    /// Claims `closing` and its own pin atomically, joins other pins, destroys.
    /// A competing close sees a non-open state and gets `.closed`.
    @discardableResult
    func close() throws(DecoderError) -> RetireOutcome {
        gate.lock()
        guard state == .open, let handle else { gate.unlock(); throw DecoderError(.closed, operation: .close) }
        state = .closing; pins += 1
        while pins > 1 { gate.wait() }
        gate.unlock()
        let result = engine.destroy(handle)
        gate.lock()
        pins -= 1
        if result == MAV_WOULD_BLOCK || result == MAV_REENTRANT_CALL {
            state = .open; gate.broadcast(); gate.unlock()
            throw DecoderError(result, operation: .close)
        }
        state = .closed; self.handle = nil; gate.broadcast(); gate.unlock()
        // Native retirement happened: balance the engine context reference.
        Unmanaged.passUnretained(self).release()
        guard result == MAV_OK else { throw DecoderError(result, operation: .close) }
        return .retired
    }

    /// One retirement attempt for an abandoned core; never throws.
    func retireAttempt() -> RetireOutcome {
        do { return try close() }
        catch { return error.code == .busy || error.code == .reentrantCall ? .busy : (error.code == .closed ? .alreadyClosed : .retired) }
    }

    /// Called from the public wrapper's deinit. No public call can be pinned then.
    func abandon() {
        gate.lock()
        abandoned = true
        let open = state == .open
        gate.unlock()
        guard open else { return }
        if CallbackDepth.current > 0 {
            // Never wait inside the callback frame that dropped the last reference.
            Retirement.shared.enqueue(self)
        } else if retireAttempt() == .busy {
            Retirement.shared.enqueue(self)
        }
    }

    /// Retirement servicing waits for every in-progress facade callback frame,
    /// including the one that requested retirement, to return.
    func waitForCallbackFramesToReturn() {
        gate.lock(); while activeCallbacks > 0 { gate.wait() }; gate.unlock()
    }

    // MARK: Callback delivery

    func enterCallback() { gate.lock(); activeCallbacks += 1; gate.unlock() }
    func exitCallback() { gate.lock(); activeCallbacks -= 1; if activeCallbacks == 0 { gate.broadcast() }; gate.unlock() }

    func deliver(_ source: UnsafePointer<mav_completion>) {
        var copy = mav_completion()
        copy.struct_size = UInt32(MemoryLayout<mav_completion>.size); copy.version = UInt32(MAV_ABI_VERSION)
        let copied = engine.completionCopy(source, &copy) == MAV_OK
        let contextPointer: UnsafeMutableRawPointer? = copied ? copy.caller_context : Self.callerContext(source)
        let context = contextPointer.map { Unmanaged<ContextBox>.fromOpaque($0).takeRetainedValue().value } ?? nil
        guard copied else {
            // Unreadable completion metadata from a conforming engine is impossible;
            // still deliver exactly one terminal failure for the consumed context.
            onCompletion(DecodeCompletion(frameID: 0, generation: 0, status: .failed,
                error: DecoderError(.invalidArgument, operation: .completion), backendStatus: 0, context: context, frame: nil,
                presentationTime: nil, duration: nil, color: VideoColor(), width: 0, height: 0, bitDepth: 0, pixelFormat: 0,
                hardwareAccelerated: false, internalSamples: 0, displayedOutputs: 0, showExistingFrame: false,
                timing: CompletionTiming(), trace: nil))
            return
        }
        var stage = mav_decode_trace()
        stage.struct_size = UInt32(MemoryLayout<mav_decode_trace>.size); stage.version = UInt32(MAV_ABI_VERSION)
        let trace = engine.decodeTrace(source, &stage) == MAV_OK ? DecodeTrace(stage) : nil
        let status: DecodeCompletion.Status = switch copy.status {
            case MAV_COMPLETION_OUTPUT: .output
            case MAV_COMPLETION_NO_DISPLAY: .noDisplay
            case MAV_COMPLETION_DROPPED: .dropped
            case MAV_COMPLETION_CANCELLED: .cancelled
            default: .failed
        }
        let color = VideoColor(copy.color)
        let width = Int(copy.width), height = Int(copy.height), bitDepth = Int(copy.bit_depth)
        // Retain outputs before returning from the C callback.
        var frame: DecodedVideoFrame?
        if status == .output {
            if let buffer = copy.pixel_buffer {
                frame = DecodedVideoFrame(pixelBuffer: buffer.takeUnretainedValue(), width: width, height: height, bitDepth: bitDepth, color: color)
            } else if let gpu = copy.gpu_frame, let lease = MAVGPUFrameLease(gpu, engine: engine) {
                frame = DecodedVideoFrame(lease: lease, width: width, height: height, bitDepth: bitDepth, color: color)
            }
        }
        let error: DecoderError? = status == .failed || copy.result != MAV_OK
            ? DecoderError(copy.result == MAV_OK ? MAV_DECODER_FAILED : copy.result, operation: .completion, backendStatus: copy.backend_status)
            : nil
        onCompletion(DecodeCompletion(frameID: copy.frame_id, generation: copy.generation, status: status, error: error,
            backendStatus: copy.backend_status, context: context, frame: frame, presentationTime: MediaTime(copy.pts), duration: MediaTime(copy.duration),
            color: color, width: width, height: height, bitDepth: bitDepth, pixelFormat: copy.pixel_format,
            hardwareAccelerated: copy.hardware_accelerated != 0, internalSamples: Int(copy.internal_samples),
            displayedOutputs: Int(copy.displayed_outputs), showExistingFrame: copy.show_existing_frame != 0,
            timing: CompletionTiming(copy.trace), trace: trace))
    }

    private static func callerContext(_ source: UnsafePointer<mav_completion>) -> UnsafeMutableRawPointer? {
        let raw = UnsafeRawPointer(source)
        let size = raw.loadUnaligned(as: UInt32.self)
        let offset = MemoryLayout<mav_completion>.offset(of: \.caller_context)!
        guard Int(size) >= offset + MemoryLayout<UnsafeMutableRawPointer?>.size else { return nil }
        return raw.loadUnaligned(fromByteOffset: offset, as: UnsafeMutableRawPointer?.self)
    }
}

@available(macOS 14, iOS 17, tvOS 17, *)
private func withSpans<R>(_ spans: [Data], _ body: (UnsafeBufferPointer<mav_span>) -> R) -> R {
    var native: [mav_span] = []
    native.reserveCapacity(spans.count)
    func pinSpan(_ index: Int) -> R {
        if index == spans.count { return native.withUnsafeBufferPointer(body) }
        return spans[index].withUnsafeBytes { bytes in
            native.append(mav_span(data: bytes.bindMemory(to: UInt8.self).baseAddress, size: bytes.count))
            return pinSpan(index + 1)
        }
    }
    return pinSpan(0)
}

// Both trampolines run the whole delivery inside one facade callback frame so that
// a last reference dropped anywhere in it (user closure, context, frame) is detected.
@available(macOS 14, iOS 17, tvOS 17, *)
private func facadeCompletionTrampoline(_ context: UnsafeMutableRawPointer?, _ completion: UnsafePointer<mav_completion>?) {
    guard let context, let completion else { return }
    let core = Unmanaged<DecoderCore>.fromOpaque(context).takeUnretainedValue()
    core.enterCallback()
    CallbackDepth.run { core.deliver(completion) }
    core.exitCallback()
}

@available(macOS 14, iOS 17, tvOS 17, *)
private func facadeCapacityTrampoline(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let core = Unmanaged<DecoderCore>.fromOpaque(context).takeUnretainedValue()
    // Nonterminal hints are disabled once closing.
    guard core.isOpen, let onCapacity = core.onCapacity else { return }
    core.enterCallback()
    CallbackDepth.run { onCapacity() }
    core.exitCallback()
}

// MARK: - Deferred retirement

/// Serial queue servicing cores abandoned inside callbacks or while busy.
/// The retry budget bounds only busy-result retries/backoff; native drain/destroy
/// and queue delay can take longer. There is no wall-time guarantee.
@available(macOS 14, iOS 17, tvOS 17, *)
final class Retirement: @unchecked Sendable {
    static let shared = Retirement()
    /// Busy-retry budget per abandoned core (tunable; design example 5 s).
    static let retryBudgetNanoseconds: UInt64 = 5_000_000_000
    private let queue = DispatchQueue(label: "moonlight.apple.decoder.retirement", qos: .utility)
    private let lock = NSLock()
    private var leaked: [DecoderCore] = []       // intentionally never freed
    private let log = Logger(subsystem: "MoonlightAppleDecoder", category: "retirement")
    private var budgetNanoseconds = Retirement.retryBudgetNanoseconds

    /// Tests shorten the busy-retry budget.
    func setBudget(nanoseconds: UInt64) { lock.lock(); budgetNanoseconds = nanoseconds; lock.unlock() }

    var leakCount: Int { lock.lock(); defer { lock.unlock() }; return leaked.count }

    func enqueue(_ core: DecoderCore) {
        let start = DispatchTime.now().uptimeNanoseconds
        queue.async { self.service(core, start: start, attempt: 0) }
    }

    private func service(_ core: DecoderCore, start: UInt64, attempt: Int) {
        core.waitForCallbackFramesToReturn()
        guard core.retireAttempt() == .busy else { return }
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        lock.lock(); let budget = budgetNanoseconds; lock.unlock()
        if elapsed >= budget {
            lock.lock(); leaked.append(core); lock.unlock()
            // Privacy-safe accounting: a count only, no stream data.
            log.fault("Abandoned decoder stayed busy past its retry budget; leaked intentionally")
            return
        }
        let delay = min(100, 1 << min(attempt, 7))   // capped exponential backoff, ms
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { self.service(core, start: start, attempt: attempt + 1) }
    }
}
