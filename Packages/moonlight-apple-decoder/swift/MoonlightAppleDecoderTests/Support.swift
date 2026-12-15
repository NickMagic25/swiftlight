import Foundation
import ObjectiveC
import Metal
import MoonlightAppleVideo
import MAVFakeEngine
@testable import MoonlightAppleDecoder

/// The production engine source compiled against the portable fake backend.
extension NativeEngine {
    static let fake = NativeEngine(
        create: mavfake_decoder_create, submit: mavfake_decoder_submit_copy, waitForCapacity: mavfake_decoder_wait_for_capacity,
        drain: mavfake_decoder_drain, reset: mavfake_decoder_reset, destroy: mavfake_decoder_destroy,
        metrics: mavfake_decoder_get_metrics, completionCopy: mavfake_completion_copy,
        decodeTrace: mavfake_completion_get_decode_trace, capability: mavfake_query_capability,
        profileCapability: mavfake_query_profile_capability, gpuRetain: mavfake_gpu_frame_retain,
        gpuRelease: mavfake_gpu_frame_release, gpuPlane: mavfake_gpu_frame_plane, gpuChroma: mavfake_gpu_frame_chroma)

    /// Fake engine whose destroy reports WOULD_BLOCK while `BusyDestroy.active`.
    static let busyDestroy: NativeEngine = {
        var engine = NativeEngine.fake
        engine.destroy = { handle in BusyDestroy.active ? MAV_WOULD_BLOCK : mavfake_decoder_destroy(handle) }
        return engine
    }()
}

extension NativeEngine {
    /// The fake engine with counting gpu-frame hooks (see `mav_fake_set_gpu_frame`).
    static let fakeGPU: NativeEngine = {
        var engine = NativeEngine.fake
        engine.gpuRetain = mav_fake_gpu_retain; engine.gpuRelease = mav_fake_gpu_release
        engine.gpuPlane = mav_fake_gpu_plane; engine.gpuChroma = mav_fake_gpu_chroma
        return engine
    }()
}

/// TEST ONLY stand-ins for Metal objects so the lease path runs without a GPU: plain
/// Objective-C objects declared (at runtime) to conform to `MTLTexture`/`MTLDevice`.
/// The lease only casts its planes and reads `device`; nothing else may be called.
final class FakeMetalDevice: NSObject, @unchecked Sendable {
    static let conforms: Void = { _ = class_addProtocol(FakeMetalDevice.self, objc_getProtocol("MTLDevice")!) }()
    override init() { _ = Self.conforms; super.init() }
}
final class FakeMetalTexture: NSObject, @unchecked Sendable {
    static let conforms: Void = { _ = class_addProtocol(FakeMetalTexture.self, objc_getProtocol("MTLTexture")!) }()
    @objc let device: FakeMetalDevice
    init(device: FakeMetalDevice) { _ = Self.conforms; self.device = device; super.init() }
}

enum BusyDestroy {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value = false
    static var active: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// Synthetic AV1 syntax (parser/fake-backend tests only), ported from tests/test_stream.hpp.
enum AV1 {
    private struct Writer {
        var bytes: [UInt8] = []; var position = 0
        mutating func bits(_ value: UInt32, _ count: Int) {
            for i in stride(from: count, to: 0, by: -1) {
                if position % 8 == 0 { bytes.append(0) }
                bytes[bytes.count - 1] |= UInt8(((value >> UInt32(i - 1)) & 1) << UInt32(7 - position % 8))
                position += 1
            }
        }
        mutating func trailing() { bits(1, 1); while position % 8 != 0 { bits(0, 1) } }
    }
    private static func obu(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] {
        var result: [UInt8] = [(type << 3) | 2]
        var size = payload.count
        repeat { let byte = UInt8(size & 127); size >>= 7; result.append(byte | (size != 0 ? 128 : 0)) } while size != 0
        return result + payload
    }
    static func sequence(depth: UInt32 = 8, width: UInt32 = 64, height: UInt32 = 64, chroma: UInt32 = 1) -> [UInt8] {
        var w = Writer()
        w.bits(chroma == 3 ? 1 : 0, 3); w.bits(0, 1); w.bits(0, 1)
        w.bits(0, 1); w.bits(0, 1); w.bits(0, 5)
        w.bits(0, 12); w.bits(0, 5)
        w.bits(15, 4); w.bits(15, 4); w.bits(width - 1, 16); w.bits(height - 1, 16)
        w.bits(0, 1); w.bits(0, 3)
        w.bits(0, 5); w.bits(1, 1); w.bits(1, 1)
        w.bits(0, 3); w.bits(depth == 10 ? 1 : 0, 1)
        if chroma != 3 { w.bits(0, 1) }
        w.bits(1, 1); w.bits(depth == 10 ? 9 : 1, 8); w.bits(depth == 10 ? 16 : 1, 8); w.bits(depth == 10 ? 9 : 1, 8)
        w.bits(0, 1)
        if chroma != 3 { w.bits(0, 2) }
        w.bits(0, 1); w.bits(0, 1)
        w.trailing(); return obu(1, w.bytes)
    }
    static func frame(key: Bool = true, display: Bool = true) -> [UInt8] {
        var w = Writer()
        w.bits(0, 1); w.bits(key ? 0 : 1, 2); w.bits(display ? 1 : 0, 1)
        if !display { w.bits(1, 1) }
        if !key || !display { w.bits(1, 1) }
        w.bits(1, 1); w.bits(0, 1); w.bits(0, 1)
        if !key || !display { w.bits(1, 8) }
        w.bits(0, 16); w.trailing(); return obu(6, w.bytes)
    }
    static func key(chroma: UInt32 = 1) -> Data { Data(sequence(chroma: chroma) + frame()) }
    static var inter: Data { Data(frame(key: false)) }
}

/// Thread-safe completion log.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DecodeCompletion] = []
    var onEach: (@Sendable (DecodeCompletion) -> Void)?
    var completions: [DecodeCompletion] { lock.lock(); defer { lock.unlock() }; return values }
    /// Drops the recorded completions (and the contexts they hold).
    func clear() { lock.lock(); values = []; lock.unlock() }
    func record(_ completion: DecodeCompletion) {
        lock.lock(); values.append(completion); let hook = onEach; lock.unlock()
        hook?(completion)
    }
}

/// Holds the decoder so a callback can reach it (or drop it) without a cycle.
final class DecoderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: VideoDecoder?
    var decoder: VideoDecoder? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); let old = stored; stored = newValue; lock.unlock(); _ = old }
    }
    /// Drops the reference outside the lock so a deinit never runs under it.
    func take() -> VideoDecoder? { lock.lock(); defer { lock.unlock() }; let value = stored; stored = nil; return value }
}

final class Token: @unchecked Sendable { let id: Int; init(_ id: Int) { self.id = id } }

/// A context that reports its own deinitialization, to observe context release.
final class ReleaseProbe: @unchecked Sendable {
    let id: Int
    private let onRelease: @Sendable () -> Void
    init(_ id: Int, onRelease: @escaping @Sendable () -> Void) { self.id = id; self.onRelease = onRelease }
    deinit { onRelease() }
}

func makeDecoder(_ recorder: Recorder, engine: NativeEngine = .fake, maxFramesInFlight: Int = 2,
                 chroma: DecoderConfiguration.ChromaFormat = .inferred,
                 capacity: (@Sendable () -> Void)? = nil) throws -> VideoDecoder {
    var configuration = DecoderConfiguration(codec: .av1)
    configuration.maxFramesInFlight = maxFramesInFlight; configuration.chromaFormat = chroma
    return try VideoDecoder(configuration, engine: engine, onCompletion: { recorder.record($0) }, onCapacityAvailable: capacity)
}

func eventually(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end { if condition() { return true }; usleep(1000) }
    return condition()
}
