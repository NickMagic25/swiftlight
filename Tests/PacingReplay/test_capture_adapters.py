#!/usr/bin/env python3
"""CPU-only checks of the production capture gates and terminal lifecycle methods.

The complete capture reducer/configuration and exact mobile admission, periodic,
finish and surface-refresh methods, plus Mac finish/teardown methods, are compiled
in three modes. Scalar collaborators replace app/UI/transport/filesystem objects;
the mobile capture encoder boundary is a recording stub. No app, display, GPU,
network, native decoder, signing or device API is exercised.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def extract(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


STUBS = r'''
import Foundation
func CACurrentMediaTime() -> Double { 100 }
final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ value: String) { lock.lock(); entries.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return entries }
}
struct StreamSettings {}
struct StreamRenderOptions { var nativePQOutput = false; var useFrameAutoreleasePool = true }
struct StreamRequest {}
struct StreamStatisticsSnapshot {}
struct StreamStatisticsPreferences {}
struct PresentationTiming { let actualPresentationNanoseconds: UInt64 }
struct RenderStatistics { let presentationTimings = [PresentationTiming(actualPresentationNanoseconds: 70_000_000_000)] }
struct StreamDiagnosticTimeline {
    var trace: Trace?
    init(trace: Trace? = nil) { self.trace = trace }
    mutating func finish(_ stream: StreamStatisticsSnapshot, outcome: String) { trace?.add("timeline.finish") }
}
final class StreamingPipeline: @unchecked Sendable {
    let trace: Trace
    let pacingRecorder: PacingCaptureRecorder?
    let renderStatistics = RenderStatistics()
    @MainActor var refreshPresentationDiagnostics: (() -> Void)?
    init(_ plan: PacingCapturePlan?, trace: Trace = Trace()) {
        self.trace = trace
        pacingRecorder = plan.map { PacingCaptureRecorder(plan: $0) }
        if let recorder = pacingRecorder, let token = recorder.observeSource(hostFrameID: 1, rtpTimestamp: 9_000, at: 90) {
            recorder.admitted(token, at: 90.001); recorder.decoded(token, generation: 7, at: 90.002)
        }
    }
    func recordPacingEnvironment() { trace.add("environment") }
    func pacingCapture(finish: Bool = false) -> PacingCaptureSnapshot? {
        if finish { trace.add("capture.finish") }
        return pacingRecorder?.capture(at: 100, finish: finish)
    }
    func closeAdmission() { trace.add("closeAdmission") }
    func close() { trace.add("decoder.close") }
}
final class StreamTransport: @unchecked Sendable {
    let trace: Trace
    init(_ trace: Trace) { self.trace = trace }
    func releaseAllInputs() { trace.add("releaseInputs") }
    func cancelStart() { trace.add("cancelStart") }
    func stop() async { trace.add("transport.stop") }
}
struct Hierarchy { let capturedAtMediaTimeSeconds: Double }
final class HierarchyCapture {
    var value: Hierarchy?
    func capture(from: MobileSurface) -> Hierarchy? { value }
}
@MainActor final class MobileSurface {
    let pipeline: StreamingPipeline
    var stopped = false
    let hierarchyCapture = HierarchyCapture()
    var recordedHierarchyTime: Double?
    var runtimeRecords = 0
    init(_ pipeline: StreamingPipeline) { self.pipeline = pipeline }
    func recordPresentationRuntime() { runtimeRecords += 1 }
__REFRESH__
}
@MainActor final class MobileStreamDiagnostics {
    var captures: [PacingCaptureSnapshot?] = []
    var terminalFlags: [Bool] = []
__MOBILE__
    private func capture(pipeline: StreamingPipeline?, transport: StreamTransport?, request: StreamRequest?,
                         stream: StreamStatisticsSnapshot, renderer: RenderStatistics?,
                         statisticsOverlayVisible: Bool, controlsVisible: Bool, inputEnabled: Bool,
                         statisticsPreferences: StreamStatisticsPreferences?, phase: String, terminal: Bool, now: Double) {
        pipeline?.trace.add(terminal ? "mobile.terminal" : "mobile.checkpoint")
        captures.append(pipeline?.pacingCapture(finish: terminal)); terminalFlags.append(terminal)
        sampleCount += 1
    }
    #endif
}
struct FileManager: Sendable {
    static let `default` = FileManager()
    let temporaryDirectory = URL(fileURLWithPath: "/fake-temporary")
    func createDirectory(at: URL, withIntermediateDirectories: Bool) throws {}
}
struct MockData {
    enum Options { case atomic }
    let trace: Trace
    func write(to: URL, options: Options) throws { trace.add("file.write") }
}
struct State {
    enum Phase: String { case streaming, stopped }
    enum Event { case stopped }
    var phase = Phase.streaming
    mutating func apply(_ event: Event) { phase = .stopped }
}
struct Sampler { func resetPresentationSample() {} }
struct Window { func endSession() {} }
@MainActor final class ClientModel {
    let trace: Trace
    var diagnosticTimeline: StreamDiagnosticTimeline?
    var streamStatisticsSnapshot = StreamStatisticsSnapshot()
    var pipeline: StreamingPipeline?
    var transport: StreamTransport?
    var lastStreamDiagnostics: MockData?
    var message = ""
    var state = State()
    var connectionTask: Task<Void, Never>?
    var stoppingTask: Task<Void, Never>?
    var inputCaptured = true
    var showingStreamStatistics = true
    var streamStatisticRows: [Int] = []
    var statisticsSampler = Sampler()
    var streamWindow = Window()
    var activity: (any NSObjectProtocol)?
    var hostInfo: Int?
    var frozen: PacingCaptureSnapshot?
    init(_ pipeline: StreamingPipeline) {
        self.pipeline = pipeline; trace = pipeline.trace
        transport = StreamTransport(trace); diagnosticTimeline = .init(trace: trace)
    }
    func refreshStreamStatistics() { trace.add("statistics.refresh") }
    func diagnosticsData() throws -> MockData {
        trace.add("snapshot.encode")
        precondition(pipeline != nil && transport != nil, "snapshot must retain live native owners")
        frozen = pipeline?.pacingCapture()
        return MockData(trace: trace)
    }
    func applyHostInfo(_ value: Int) {}
    func resumeHostPolling(immediately: Bool) {}
    func runTeardown() { teardown() }
__MAC_FINISH__
__TEARDOWN__
}
'''

CASES = r'''
@main struct Main {
    @MainActor static func main() async throws {
        var rows: [[String: Any]] = []
        func check(_ name: String, _ condition: Bool) { rows.append(["case": name, "passed": condition]) }
        #if DEBUG || SWIFTLIGHT_BENCHMARK_CAPTURE
        let supported = true
        #else
        let supported = false
        #endif
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let runtime = ["SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_PROFILE": "benchmark240-v1"]
        let plan = try StreamPacingDiagnostics.configuration(environment: runtime)
        check("runtime-plus-compile-gate", (plan != nil) == supported)
        check("runtime-default-off", StreamPacingDiagnostics.plan(environment: [:]) == nil)
        check("runtime-exact-value", StreamPacingDiagnostics.plan(environment: ["SWIFTLIGHT_PACING_CAPTURE": "true"]) == nil)
        if let plan {
            check("versioned-budget-exact", plan.budgets == .benchmark240V1 && plan.budgets.frameRecords == 262_144 &&
                plan.budgets.pendingJoins == 262_144 && plan.budgets.dedupKeys == 262_144 &&
                plan.budgets.presentationAttempts == 524_288 && plan.budgets.metadataEntries == 65_536 &&
                plan.budgets.aggregateBins == 901 && plan.budgets.maximumDurationSeconds == 900)
            let legacy = try StreamPacingDiagnostics.configuration(environment: ["SWIFTLIGHT_PACING_CAPTURE": "1"])
            check("omitted-profile-keeps-legacy-budget", legacy?.budgets == PacingCaptureBudgets())
            for profile in ["", "benchmark240-v1 ", "benchmark240-v2", "Benchmark240-v1"] {
                var invalid = runtime; invalid["SWIFTLIGHT_PACING_PROFILE"] = profile
                do { _ = try StreamPacingDiagnostics.configuration(environment: invalid); check("profile-rejected-" + profile, false) }
                catch { check("profile-rejected-" + profile, error as? StreamPacingDiagnostics.ConfigurationError == .unsupportedProfile) }
                check("profile-no-fallback-" + profile, StreamPacingDiagnostics.plan(environment: invalid) == nil)
            }
        }
        let legacyEnv = ["SWIFTLIGHT_LATENCY_CAPTURE": "1", "SWIFTLIGHT_LATENCY_TRIAL": "baseline-off",
                         "SWIFTLIGHT_LATENCY_NATIVE_PQ": "1", "SWIFTLIGHT_LATENCY_FRAME_POOL": "0"]
        check("legacy-latency-debug-only", (MobileStreamDiagnostics.makeIfEnabled(settings: .init(), environment: legacyEnv) != nil) == debug)
        let pipeline = StreamingPipeline(plan)
        let surface = MobileSurface(pipeline)
        surface.refreshPresentationDiagnostics()
        check("pacing-refresh-without-hierarchy", surface.runtimeRecords == (supported ? 1 : 0))
        surface.stopped = true; surface.refreshPresentationDiagnostics()
        check("stopped-refresh-no-op", surface.runtimeRecords == (supported ? 1 : 0))
        let defaultSurface = MobileSurface(StreamingPipeline(nil))
        defaultSurface.refreshPresentationDiagnostics()
        check("default-no-hierarchy-no-op", defaultSurface.runtimeRecords == 0)
        var captureEnv = runtime; captureEnv.merge(legacyEnv) { current, _ in current }
        let mobile = MobileStreamDiagnostics.makeIfEnabled(settings: .init(), environment: captureEnv)
        check("mobile-capture-gate", (mobile != nil) == supported)
        check("mobile-invalid-profile-no-fallback", MobileStreamDiagnostics.makeIfEnabled(settings: .init(), environment: [
            "SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_PROFILE": "benchmark240-v2"]) == nil)
        if let mobile {
            check("legacy-render-overrides-debug-only", mobile.renderOptions.nativePQOutput == debug && mobile.renderOptions.useFrameAutoreleasePool == !debug)
            for _ in 0..<5 {
                mobile.recordIfDue(pipeline: pipeline, transport: nil, request: nil, stream: .init(),
                    statisticsOverlayVisible: false, controlsVisible: false, inputEnabled: true)
            }
            check("pacing-no-periodic-latency-checkpoints", mobile.captures.isEmpty && !pipeline.trace.values.contains("mobile.checkpoint"))
            mobile.finish(pipeline: pipeline, transport: nil, request: nil, stream: .init(),
                statisticsOverlayVisible: false, controlsVisible: false, inputEnabled: true, phase: "stopped")
            mobile.finish(pipeline: pipeline, transport: nil, request: nil, stream: .init(),
                statisticsOverlayVisible: false, controlsVisible: false, inputEnabled: true, phase: "stopped")
            mobile.recordIfDue(pipeline: pipeline, transport: nil, request: nil, stream: .init(),
                statisticsOverlayVisible: false, controlsVisible: false, inputEnabled: true)
            await mobile.waitForWrites()
            check("mobile-terminal-one-shot-real-reducer", mobile.terminalFlags == [true] && mobile.captures.count == 1 &&
                mobile.captures[0]?.finished == true && mobile.captures[0]?.frames.count == 1)
            check("mobile-periodic-refresh-bounded", pipeline.trace.values.filter { $0 == "environment" }.count == 1)
        }
        if let latency = MobileStreamDiagnostics.makeIfEnabled(settings: .init(), environment: legacyEnv) {
            let oldPipeline = StreamingPipeline(nil)
            latency.recordIfDue(pipeline: oldPipeline, transport: nil, request: nil, stream: .init(),
                statisticsOverlayVisible: false, controlsVisible: false, inputEnabled: true)
            check("Debug-legacy-checkpoint-preserved", debug && latency.terminalFlags == [false] && oldPipeline.trace.values.contains("mobile.checkpoint"))
        }
        // Both runtime-enabled and runtime-disabled paths use the actual Mac
        // teardown/finish bodies. The filesystem collaborator records writes.
        for enabled in [true, false] {
            let macPipeline = StreamingPipeline(enabled ? plan : nil)
            let model = ClientModel(macPipeline)
            model.runTeardown()
            let stopping = model.stoppingTask
            await stopping?.value
            model.finishStreamDiagnostics()
            let events = model.trace.values
            func before(_ a: String, _ b: String) -> Bool {
                guard let first = events.firstIndex(of: a), let second = events.firstIndex(of: b) else { return false }
                return first < second
            }
            check("Mac-owners-and-freeze-before-teardown-" + String(enabled), model.lastStreamDiagnostics != nil &&
                before("capture.finish", "snapshot.encode") && before("snapshot.encode", "releaseInputs") &&
                before("releaseInputs", "closeAdmission") && before("closeAdmission", "transport.stop") &&
                before("transport.stop", "decoder.close"))
            check("Mac-terminal-snapshot-" + String(enabled), model.frozen?.finished == (enabled && supported ? true : nil))
            check("Mac-local-export-gate-one-shot-" + String(enabled),
                events.filter { $0 == "file.write" }.count == (debug || (enabled && supported) ? 1 : 0) &&
                events.filter { $0 == "snapshot.encode" }.count == 1)
        }
        let passed = rows.allSatisfy { $0["passed"] as? Bool == true }
        print(String(decoding: try JSONSerialization.data(withJSONObject: ["passed": passed, "rows": rows], options: [.sortedKeys]), as: UTF8.self))
        exit(passed ? 0 : 1)
    }
}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, help="Optional new evidence directory; never overwrite")
    args = parser.parse_args()
    context = tempfile.TemporaryDirectory(prefix="swiftlight-capture-adapters-") if args.output is None else None
    output = Path(context.name) if context else args.output.absolute()
    if not context:
        output.mkdir(parents=True, exist_ok=False)
    mobile = (ROOT / "Sources/mobile/MobileStreamDiagnostics.swift").read_text()
    surface = (ROOT / "Sources/mobile/MobileStreamSurface.swift").read_text()
    diagnostics = (ROOT / "Sources/desktop/Diagnostics.swift").read_text()
    client = (ROOT / "Sources/desktop/ClientModel.swift").read_text()
    parts = {
        "mobile": extract(mobile, "    var renderOptions:", "    private func capture("),
        "refresh": extract(surface, "    func refreshPresentationDiagnostics()", "    private func recordPresentationRuntime()"),
        "MacFinish": extract(diagnostics, "    func finishStreamDiagnostics()", "    private func diagnosticsData()"),
        "teardown": extract(client, "    private func teardown()", "    func reconnect()"),
    }
    app_config = (ROOT / "Sources/shared/SwiftlightApp/StreamPacingDiagnostics.swift").read_text()
    # Only the package import is unnecessary when compiling the exact core source
    # beside these methods; production declarations and logic are unchanged.
    config = app_config.replace("import SwiftlightCore\n", "")
    reducer = (ROOT / "Sources/shared/SwiftlightCore/StreamPacingCapture.swift").read_text()
    fixtures = STUBS.replace("__MOBILE__", parts["mobile"]).replace("__REFRESH__", parts["refresh"])
    fixtures = fixtures.replace("__MAC_FINISH__", parts["MacFinish"]).replace("__TEARDOWN__", parts["teardown"])
    swift = output / "CaptureAdapters.swift"
    swift.write_text(reducer + "\n" + config + "\n" + fixtures + "\n" + CASES)
    hashes = {name: hashlib.sha256(value.encode()).hexdigest() for name, value in parts.items()}
    hashes.update(configuration=hashlib.sha256(app_config.encode()).hexdigest(), reducer=hashlib.sha256(reducer.encode()).hexdigest())
    results = []
    for label, flags in [("debug", ["-D", "DEBUG"]), ("optimized-capture", ["-O", "-D", "SWIFTLIGHT_BENCHMARK_CAPTURE"]), ("ordinary-release", ["-O"])]:
        binary = output / label
        command = ["swiftc", "-swift-version", "6", "-parse-as-library", "-module-cache-path", str(output / "ModuleCache"), *flags, str(swift), "-o", str(binary)]
        compile_result = subprocess.run(command, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        (output / (label + ".compile.log")).write_text(compile_result.stdout)
        if compile_result.returncode:
            print(compile_result.stdout)
            raise SystemExit(compile_result.returncode)
        run = subprocess.run([str(binary)], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        (output / (label + ".run.log")).write_text(run.stdout)
        result = json.loads(run.stdout.strip().splitlines()[-1])
        results.append({"mode": label, **result})
        if run.returncode:
            print(json.dumps(result, indent=2)); raise SystemExit(run.returncode)
    receipt = {"scope": "CPU exact-method extraction with scalar collaborators; no platform runtime acceptance", "source_sha256": hashes, "results": results}
    (output / "result.json").write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    print(json.dumps(receipt, sort_keys=True))
    if context:
        context.cleanup()


if __name__ == "__main__":
    main()
