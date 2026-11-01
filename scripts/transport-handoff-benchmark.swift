import Foundation
import CryptoKit
import Darwin
import CStreamBridge
import HandoffBenchmarkFixture
import SwiftlightCore

/// An in-process benchmark of the production compressed-frame ownership boundary.
/// Synthetic packet payloads are never submitted to a decoder or a live socket.
@main private struct TransportHandoffBenchmark {
    private struct FixtureCase {
        let name: String
        let bytes: Int
        let fragmentBytes: Int
        let pyrowave: Bool
        let lossEvery: UInt32
        var fragmentCount: Int { (bytes + fragmentBytes - 1) / fragmentBytes }
    }

    private final class Probe {
        var backend: TransportBackend = .commonC
        var retained: CompressedVideoFrame?
    }

    private struct Sample {
        let handoffWall, handoffCPU, lifecycleWall, lifecycleCPU: UInt64
    }

    private struct Configuration {
        let output: String
        let trials: Int
        let samples: Int
        let warmup: Int
        let includeRaw: Bool
    }

    private static let cases: [FixtureCase] = [
        .init(name: "hevc_42kb", bytes: 42_000, fragmentBytes: 1100, pyrowave: false, lossEvery: 0),
        .init(name: "hevc_256kb", bytes: 256_000, fragmentBytes: 1100, pyrowave: false, lossEvery: 0),
        .init(name: "pyrowave_760kb_1392b", bytes: 760_000, fragmentBytes: 1392, pyrowave: true, lossEvery: 0),
        .init(name: "pyrowave_1_14mb", bytes: 1_140_000, fragmentBytes: 1100, pyrowave: true, lossEvery: 0),
        .init(name: "pyrowave_1_14mb_partial", bytes: 1_140_000, fragmentBytes: 1100, pyrowave: true, lossEvery: 97)
    ]

    private static func fail(_ message: String) throws -> Never {
        throw NSError(domain: "TransportHandoffBenchmark", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func parse() throws -> Configuration {
        let arguments = CommandLine.arguments
        guard arguments.count == 7, let trials = Int(arguments[2]), (2...100).contains(trials),
              let samples = Int(arguments[3]), (1...10_000).contains(samples),
              let warmup = Int(arguments[4]), (0...10_000).contains(warmup),
              ["0", "1"].contains(arguments[5]), arguments[6] == "release" else {
            try fail("output.json trials samples-per-trial warmup include-raw(0/1) release")
        }
        return Configuration(output: arguments[1], trials: trials, samples: samples,
                             warmup: warmup, includeRaw: arguments[5] == "1")
    }

    private static func makeFixture(_ specification: FixtureCase) throws -> OpaquePointer {
        guard let fixture = sf_handoff_benchmark_create(specification.bytes, specification.fragmentBytes,
            specification.pyrowave, specification.lossEvery) else { try fail("Could not create \(specification.name)") }
        return fixture
    }

    @inline(never) private static func invoke(_ fixture: OpaquePointer, _ probe: Probe) -> (Int32, UInt32) {
        var completions: UInt32 = 0
        let result = sf_handoff_benchmark_invoke(fixture, probe.backend == .swiftNative, { context, frame in
            guard let context, let frame else { return -1 }
            let probe = Unmanaged<Probe>.fromOpaque(context).takeUnretainedValue()
            guard let acquired = StreamTransport.acquireVideoFrame(frame.pointee, backend: probe.backend) else { return -1 }
            probe.retained = acquired
            return 0
        }, Unmanaged.passUnretained(probe).toOpaque(), &completions)
        return (result, completions)
    }

    private static func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies both production paths after all borrowed buffers are overwritten
    /// and destroyed. Hashing, sideband traversal and assertions are never timed.
    private static func validate(_ specification: FixtureCase, backend: TransportBackend) throws -> String {
        let fixture = try makeFixture(specification)
        let probe = Probe(); probe.backend = backend
        let result = invoke(fixture, probe)
        sf_handoff_benchmark_overwrite(fixture, 0xDD)
        sf_handoff_benchmark_destroy(fixture)
        guard result.0 == 0, result.1 == 1, let frame = probe.retained else {
            try fail("\(specification.name)/\(backend): ownership completion failed")
        }
        var expected = Data(count: specification.bytes)
        expected.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
            for offset in 0..<storage.count {
                let fragment = offset / specification.fragmentBytes
                let lost = specification.lossEvery > 0 && (fragment + 1) % Int(specification.lossEvery) == 0
                storage[offset] = lost ? 0 : UInt8(truncatingIfNeeded: offset * 13 + 7)
            }
        }
        guard frame.data == expected, frame.frameID == 42, frame.payloadBytes == UInt64(specification.bytes),
              frame.receiveTimeUs == 100, frame.enqueueTimeUs == 200, frame.presentationTimeUs == 300,
              frame.rtpTimestamp == 400, frame.isIDR, frame.hdrActive,
              frame.hdrMetadata?.maxDisplayLuminance == 1000, frame.hdrMetadata?.maxContentLightLevel == 1200,
              frame.hostProcessingLatencyMilliseconds == 12.3,
              frame.transportPartial == (specification.lossEvery > 0),
              frame.pyrowaveCriticalPackets == (specification.pyrowave ? 1 : 0),
              frame.pyrowaveFragments.count == (specification.pyrowave ? specification.fragmentCount : 0),
              frame.handoffUptimeNanoseconds > 0,
              frame.enqueueUptimeNanoseconds - frame.receiveUptimeNanoseconds == 100_000,
              frame.queueOfferUptimeNanoseconds - frame.enqueueUptimeNanoseconds == 25_000 else {
            try fail("\(specification.name)/\(backend): acquired bytes or metadata changed")
        }
        if specification.lossEvery > 0 {
            guard frame.lastRequiredPacketUptimeNanoseconds == 0 else { try fail("Partial frame fabricated a packet clock") }
        } else {
            guard frame.fecReadyUptimeNanoseconds - frame.lastRequiredPacketUptimeNanoseconds == 25_000 else {
                try fail("Complete frame packet clocks changed")
            }
        }
        for (index, fragment) in frame.pyrowaveFragments.enumerated() {
            let offset = index * specification.fragmentBytes
            let lost = specification.lossEvery > 0 && (index + 1) % Int(specification.lossEvery) == 0
            let kind: PyrowaveFragment.Kind = lost ? .lost : index % 32 == 0 ? .recordStart : .data
            guard fragment.offset == UInt32(offset), fragment.length == UInt32(min(specification.fragmentBytes, specification.bytes - offset)),
                  fragment.kind == kind else { try fail("PyroWave fragment \(index) lost its boundary or kind") }
        }
        return checksum(frame.data)
    }

    private static func summary(_ values: [Double]) -> [String: Double] {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return [:] }
        func percentile(_ fraction: Double) -> Double {
            sorted[min(sorted.count - 1, max(0, Int(ceil(fraction * Double(sorted.count))) - 1))]
        }
        return ["count": Double(sorted.count), "mean": sorted.reduce(0, +) / Double(sorted.count),
                "p50": percentile(0.50), "p95": percentile(0.95), "p99": percentile(0.99),
                "minimum": sorted[0], "maximum": sorted[sorted.count - 1]]
    }

    private static func summaries(_ samples: [Sample]) -> [String: [String: Double]] {
        ["handoff_wall_us": summary(samples.map { Double($0.handoffWall) / 1000 }),
         "handoff_thread_cpu_us": summary(samples.map { Double($0.handoffCPU) / 1000 }),
         "acquire_and_release_wall_us": summary(samples.map { Double($0.lifecycleWall) / 1000 }),
         "acquire_and_release_thread_cpu_us": summary(samples.map { Double($0.lifecycleCPU) / 1000 })]
    }

    static func main() throws {
        let configuration = try parse()
        let thermalBefore = ProcessInfo.processInfo.thermalState.rawValue
        let probe = Probe()
        var fixtures: [OpaquePointer] = []
        defer { for fixture in fixtures { sf_handoff_benchmark_destroy(fixture) } }
        var correctness: [String: [String: String]] = [:]
        for specification in cases {
            var hashes: [String: String] = [:]
            for backend in TransportBackend.allCases {
                hashes[backend.rawValue] = try validate(specification, backend: backend)
            }
            guard Set(hashes.values).count == 1 else { try fail("Backends disagree for \(specification.name)") }
            correctness[specification.name] = hashes
            fixtures.append(try makeFixture(specification))
        }

        // Both paths warm the same reusable packet chain and C output storage.
        for index in cases.indices {
            for iteration in 0..<configuration.warmup {
                for backend in iteration.isMultiple(of: 2) ? TransportBackend.allCases : Array(TransportBackend.allCases.reversed()) {
                    probe.backend = backend
                    let result = invoke(fixtures[index], probe)
                    guard result.0 == 0, result.1 == 1, probe.retained != nil else { try fail("Warmup failed") }
                    probe.retained = nil
                }
            }
        }

        var samples: [String: [Sample]] = [:]
        var trials: [[String: Any]] = []
        var completed: UInt64 = 0
        // Measure timer overhead separately; raw samples are never corrected by
        // subtracting noisy estimates, especially at the distribution tails.
        var clockOverhead: [Double] = []
        for _ in 0..<1000 {
            let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            _ = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            clockOverhead.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - before) / 1000)
        }

        for trial in 0..<configuration.trials {
            for slot in cases.indices {
                let index = (slot + trial) % cases.count
                let specification = cases[index]
                let order = trial.isMultiple(of: 2) ? TransportBackend.allCases : Array(TransportBackend.allCases.reversed())
                for backend in order {
                    probe.backend = backend
                    var block: [Sample] = []
                    block.reserveCapacity(configuration.samples)
                    let blockCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    let blockWall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    for _ in 0..<configuration.samples {
                        let beforeCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                        let beforeWall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        let result = invoke(fixtures[index], probe)
                        let acquiredWall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        let acquiredCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                        probe.retained = nil
                        let releasedWall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        let releasedCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                        guard result.0 == 0, result.1 == 1 else { try fail("Measured invocation failed") }
                        completed += UInt64(result.1)
                        block.append(Sample(handoffWall: acquiredWall - beforeWall, handoffCPU: acquiredCPU - beforeCPU,
                                            lifecycleWall: releasedWall - beforeWall, lifecycleCPU: releasedCPU - beforeCPU))
                    }
                    let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - blockWall
                    let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - blockCPU
                    samples[specification.name + "/" + backend.rawValue, default: []].append(contentsOf: block)
                    trials.append(["trial": trial, "case": specification.name, "backend": backend.rawValue,
                                   "order": order.map(\.rawValue), "summaries": summaries(block),
                                   "block_wall_us_per_frame": Double(wall) / Double(configuration.samples) / 1000,
                                   "block_thread_cpu_us_per_frame": Double(cpu) / Double(configuration.samples) / 1000])
                }
            }
        }

        var results: [[String: Any]] = []
        for specification in cases {
            for backend in TransportBackend.allCases {
                let measured = samples[specification.name + "/" + backend.rawValue] ?? []
                var result: [String: Any] = ["case": specification.name, "backend": backend.rawValue,
                    "payload_bytes": specification.bytes, "fragment_bytes": specification.fragmentBytes,
                    "fragment_count": specification.fragmentCount, "loss_every_nth_fragment": specification.lossEvery,
                    "summaries": summaries(measured),
                    "nominal_payload_copy_or_zero_bytes_per_frame": specification.bytes * (backend == .commonC ? 2 : 1),
                    "copy_accounting": "source-code model, not measured memory traffic; excludes metadata and allocator copies",
                    "allocation_accounting": backend == .commonC ?
                        "owned Data and optional Swift sideband array; C staging is reused; allocation calls not measured" :
                        "owned payload storage, Data ownership, optional Swift sideband storage/growth; allocation calls not measured"]
                if configuration.includeRaw {
                    result["raw_samples_ns_columns"] = ["handoff_wall", "handoff_thread_cpu", "acquire_release_wall", "acquire_release_thread_cpu"]
                    result["raw_samples_ns"] = measured.map { [$0.handoffWall, $0.handoffCPU, $0.lifecycleWall, $0.lifecycleCPU] }
                }
                results.append(result)
            }
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let report: [String: Any] = ["schema_version": 1, "scope": "Release in-process compressed-frame acquire/release microbenchmark; no sockets, RTP/FEC work, decoder, GPU, display or live latency",
            "fixture_provenance": "synthetic deterministic payloads in real common-c LENTRY linked chains; frame sizes are test cases, not captured traffic",
            "trial_order": "backend order alternates each trial; case order rotates; one shared packet chain per case; buffers allocated before warmup",
            "timing_scope": "handoff includes production consume_frame and Swift acquisition through callback return; lifecycle also releases the acquired owner; checks and checksums are outside intervals",
            "clock_measurement_overhead_wall_us": summary(clockOverhead), "timing_overhead_subtracted": false,
            "trials": configuration.trials, "samples_per_trial_per_backend": configuration.samples,
            "warmup_frames_per_case_per_backend": configuration.warmup, "measured_completions": completed,
            "ownership_and_metadata_validation": "PASS after overwriting/destroying borrowed source and C staging",
            "correctness_sha256": correctness, "results": results, "trial_results": trials,
            "thermal_state_before": thermalBefore, "thermal_state_after": ProcessInfo.processInfo.thermalState.rawValue,
            "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "process_max_resident_bytes": usage.ru_maxrss, "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "allocation_profiler_run": false]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: configuration.output))
        print("Transport handoff: \(completed) measured completions; correctness passed; \(configuration.output)")
    }
}
