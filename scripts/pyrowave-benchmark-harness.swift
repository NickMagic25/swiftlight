import Foundation
import CryptoKit
import Metal
import SwiftlightVideo

private struct OutputSample: Sendable {
    let id: UInt64
    let generation: UInt64
    let admission: UInt64
    let callback: UInt64
    let stages: DecodeStageTiming?

    func json() throws -> [String: Any] {
        var result: [String: Any] = ["frame_id": id, "generation": generation,
            "admission_ns": admission, "callback_ns": callback]
        if let stages {
            // Encode after timing. Optional new Codable fields remain visible
            // without requiring them to exist in the baseline's static API.
            result["decode_stages"] = try jsonObject(stages)
            result["preparation_ms"] = stages.preparationMilliseconds
            result["backend_preparation_ms"] = stages.backendPreparationMilliseconds
            result["backend_call_ms"] = stages.backendCallMilliseconds
            result["gpu_queue_ms"] = stages.gpuCommitToStartMilliseconds
            result["gpu_execution_ms"] = stages.gpuExecutionMilliseconds
            result["gpu_end_to_callback_ms"] = stages.gpuEndToCallbackMilliseconds
        }
        return result
    }
}

private func jsonObject<T: Encodable>(_ value: T) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class Samples: @unchecked Sendable {
    // Callback work is scalar capture plus one last-frame retain. No JSON,
    // readback, decoder control or additional video implementation runs here.
    private let lock = NSLock()
    private var values: [OutputSample] = []
    private var count = 0
    private var generation: UInt64?
    private var retained: DecodedFrame?
    func append(_ frame: DecodedFrame, warmup: UInt64) {
        lock.lock(); defer { lock.unlock() }
        count += 1
        if generation == nil { generation = frame.generation }
        // Callback order need not match submission order. The checksum selects
        // the final submitted ID, never whichever callback happened to run last.
        if retained == nil || frame.id > retained!.id { retained = frame }
        guard frame.id > warmup else { return }
        values.append(OutputSample(id: frame.id, generation: frame.generation,
            admission: frame.admissionNanoseconds, callback: frame.callbackNanoseconds,
            stages: frame.decodeStages))
    }
    var snapshot: (Int, [OutputSample], UInt64?) { lock.lock(); defer { lock.unlock() }; return (count, values, generation) }
    var lastFrame: DecodedFrame? { lock.lock(); defer { lock.unlock() }; return retained }
    func releaseFrame() { lock.lock(); retained = nil; lock.unlock() }
}

/// Compile this same source against baseline and candidate production modules.
/// There is no network, drawable, presentation or alternate decoder in this probe.
@main struct PyrowaveBenchmark {
    private static func checksum(_ samples: Samples, width: Int, height: Int) throws -> [String: Any] {
        // The local frame, renderer and readback target all leave this scope
        // before the caller releases Samples and checks post-close ownership.
        guard let frame = samples.lastFrame else { throw failure(5, "No output for renderer checksum") }
        let renderer = try MetalVideoRenderer()
        let target = try renderer.makeReadbackTarget(width: width, height: height)
        guard try renderer.render(frame, into: target) else { throw failure(6, "Last-frame render was not admitted") }
        try renderer.waitUntilIdleForValidation()
        var pixels = Data(count: width * height * 16)
        pixels.withUnsafeMutableBytes { target.getBytes($0.baseAddress!, bytesPerRow: width * 16,
            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        return ["rendered_rgba32float_sha256": sha256(pixels), "checksum_frame_id": frame.id,
            "checksum_scope": "last_output_frame_only", "checksum_frames": 1,
            "renderer_statistics": try jsonObject(renderer.statistics), "gpu_device": renderer.device.name]
    }

    private static func failure(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "PyrowaveBenchmark", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func main() throws {
        let arguments = CommandLine.arguments
        guard [7, 8].contains(arguments.count), let fps = Double(arguments[2]), fps.isFinite, fps > 0, fps <= 1000,
              let frames = Int(arguments[3]), frames > 0, frames <= 100_000,
              let warmup = Int(arguments[4]), warmup >= 0, warmup <= 10_000,
              let depth = Int(arguments[5]), [8, 10].contains(depth) else {
            throw failure(1, "fixture fps frames warmup depth output.json [paced|saturated]")
        }
        let cadence = arguments.count == 8 ? arguments[7] : "paced"
        guard ["paced", "saturated"].contains(cadence) else { throw failure(1, "Unknown schedule mode") }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
        guard bytes.count >= 8, bytes.count <= 64 * 1024 * 1024 else { throw failure(2, "Fixture size outside parser bounds") }
        let fixtureHash = sha256(bytes)
        let executableHash = try sha256(Data(contentsOf: URL(fileURLWithPath: arguments[0])))
        func word(_ offset: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) } }
        let width = Int(word(0) & 0x3FFF) + 1, height = Int((word(0) >> 14) & 0x3FFF) + 1
        let chroma: UInt32 = (word(4) >> 26) & 1 == 1 ? 3 : 1
        let color = depth == 10 ? VideoColor(primaries: 9, transfer: 16, matrix: 9, chromaLocation: 1) : VideoColor(chromaLocation: 1)
        let ownershipBefore = DecodedFrame.ownershipStatistics
        let decoder = try VideoDecoder(codec: .pyrowave, maxFramesInFlight: 2, width: width, height: height,
            bitDepth: depth, chromaFormat: chroma, fallbackColor: color)
        defer { try? decoder.close() }
        let samples = Samples()
        decoder.setFrameAvailableHandler { [weak decoder] in
            guard let frame = decoder?.takeLatestFrame() else { return }
            samples.append(frame, warmup: UInt64(warmup))
        }
        let interval = 1_000_000_000 / fps
        let thermalBefore = ProcessInfo.processInfo.thermalState.rawValue
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let start = VideoDecoder.monotonicNanoseconds
        var submissions: [[String: Any]] = []
        submissions.reserveCapacity(frames)
        for index in 0..<(frames + warmup) {
            let scheduled = cadence == "paced" ? start + UInt64(Double(index) * interval) : 0
            while VideoDecoder.monotonicNanoseconds < scheduled {
                let remaining = scheduled - min(scheduled, VideoDecoder.monotonicNanoseconds)
                if remaining > 100_000 { Thread.sleep(forTimeInterval: Double(remaining) / 1_000_000_000) }
            }
            let input = CompressedFrame(bytes: bytes, id: UInt64(index + 1), arrivalNanoseconds: scheduled)
            let before = VideoDecoder.monotonicNanoseconds
            var result = decoder.submit(input)
            var waited: UInt64 = 0
            var blocked = 0
            // A would-block input remains unconsumed. Retry that same input once
            // after bounded capacity handling and expose the wait separately.
            if result == .wouldBlock {
                blocked += 1
                let waitStart = VideoDecoder.monotonicNanoseconds
                try decoder.waitForCapacity(timeoutNanoseconds: 1_000_000_000)
                waited += VideoDecoder.monotonicNanoseconds - waitStart
                result = decoder.submit(input)
                if result == .wouldBlock { blocked += 1 }
            }
            let returned = VideoDecoder.monotonicNanoseconds
            guard result == .accepted else { throw failure(3, "Submission \(index + 1): \(result)") }
            if index >= warmup {
                submissions.append(["frame_id": index + 1, "scheduled_ns": scheduled,
                    "first_attempt_ns": before, "accepted_return_ns": returned,
                    "capacity_wait_ns": waited, "would_block_count": blocked])
            }
        }
        try decoder.drain()
        let callbackDeadline = VideoDecoder.monotonicNanoseconds + 1_000_000_000
        while samples.snapshot.0 < frames + warmup, VideoDecoder.monotonicNanoseconds < callbackDeadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        let end = VideoDecoder.monotonicNanoseconds
        decoder.setFrameAvailableHandler(nil)
        let statistics = decoder.statistics, snapshot = samples.snapshot
        let thermalAfter = ProcessInfo.processInfo.thermalState.rawValue
        let ownershipAfterTiming = DecodedFrame.ownershipStatistics
        // Only one output is rendered after timing; this is not an every-frame
        // or corpus checksum, nor an end-to-end rendering benchmark.
        var report = try checksum(samples, width: width, height: height)
        samples.releaseFrame()
        try decoder.close()
        report.merge(["benchmark_schema_version": 2,
            "scope": "offscreen production decoder; one last-frame renderer checksum after timing; no network, drawable, physical display or input-to-photon measurement",
            "fixture_sha256": fixtureHash, "executable_sha256": executableHash,
            "compressed_bytes": bytes.count, "width": width, "height": height,
            "chroma": chroma == 3 ? "444" : "420", "bit_depth": depth,
            "requested_fps": fps, "schedule_mode": cadence, "measured_frames": frames,
            "warmup_frames": warmup, "capacity": 2, "observed_outputs_including_warmup": snapshot.0,
            "decoder_generation": snapshot.2.map { $0 as Any } ?? NSNull(),
            "measurement_start_ns": start, "measurement_end_ns": end,
            "thermal_state_before": thermalBefore, "thermal_state_after": thermalAfter,
            "low_power_mode": lowPower, "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "decoder_statistics": try jsonObject(statistics), "submissions": submissions,
            "samples": try snapshot.1.map { try $0.json() },
            "frame_ownership": ["before": try jsonObject(ownershipBefore),
                "after_timing": try jsonObject(ownershipAfterTiming),
                "after_close": try jsonObject(DecodedFrame.ownershipStatistics)]
        ]) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: arguments[6]))
        print("Wrote \(arguments[6]); Python tooling validates per-frame accounting and timing coverage")
    }
}
