import Foundation

private enum ReplayError: Error { case arguments, capture }
private struct CaptureEnvelope: Decodable { let pacingCapture: PacingCaptureSnapshot? }
private struct CaptureShape: Decodable {
    struct Version: Decodable { let schemaVersion: Int }
    let schemaVersion: Int?
    let pacingCapture: Version?
}
private struct ReplaySummary: Encodable {
    let scope = "Production pacing core; deterministic replay or explicitly supplied local capture; no renderer/host/display actions"
    let physicalAcceptanceEstablished = false
    let source: String
    let evidenceKind: PacingEvidenceKind
    let runKind: PacingRunKind
    let displayCase: PacingDisplayCase
    let reference: PacingCadenceReference
    let intended: UInt64
    let terminal: UInt64
    let admitted: UInt64
    let decoded: UInt64
    let presented: UInt64
    let censored: UInt64
    let explicitZero: UInt64
    let coverage: Double?
    let score: Double?
    let rawSourceScore: Double?
    let eligibleSeconds: Double
    let complete: Bool
    let prescribedWindowComplete: Bool
    let passesCadence: Bool
    let reasons: [PacingEvaluationReason]
    let epochCount: Int
    let fullPathSamples: Int
    let fullPathMissingSamples: Int
    let fullPathMedianSeconds: Double?
    let fullPathP99Seconds: Double?
    let frameRecordStride: Int
    let presentationRecordStride: Int
    let scalarArrayBytes: Int
    let memoryCaveat = "Swift value strides times stored counts only; excludes collection backing/dictionary/allocator overhead and is not resident memory"
    init(source: String, snapshot: PacingCaptureSnapshot, result: PacingRunEvaluation) {
        self.source = source; evidenceKind = snapshot.plan.evidenceKind
        runKind = snapshot.plan.kind
        displayCase = snapshot.plan.displayCase; reference = snapshot.plan.reference
        let a = result.accounting
        intended = a.intendedFrames; terminal = a.terminalFrames; admitted = a.admittedFrames; decoded = a.decodedFrames
        presented = a.terminals[.presented, default: 0]; censored = a.terminals[.censored, default: 0]
        explicitZero = a.terminals[.explicitZeroPresentation, default: 0]
        coverage = result.scoredAccounting.coverage; score = result.cadenceScore; eligibleSeconds = result.eligibleSeconds
        rawSourceScore = result.rawSourceCadenceScore
        complete = result.complete; prescribedWindowComplete = result.prescribedWindowComplete
        passesCadence = result.passesCadence; reasons = result.reasons; epochCount = result.epochs.count
        let latency = result.latency.firstPacketToPresentation
        fullPathSamples = latency.samples.count; fullPathMissingSamples = latency.missingSamples
        fullPathMedianSeconds = latency.medianSeconds; fullPathP99Seconds = latency.p99Seconds
        frameRecordStride = snapshot.frameRecordStride; presentationRecordStride = snapshot.presentationRecordStride
        scalarArrayBytes = snapshot.frames.count * snapshot.frameRecordStride + snapshot.presentations.count * snapshot.presentationRecordStride
    }
}

/// Replays the same source reducers used by the app. All times are injected; no sleep,
/// Metal object, transport, device, display, pairing or permission operation exists here.
@main private struct PacingReplay {
    static func main() throws {
        do { try run() }
        catch {
            // Do not echo input JSON, file contents or arbitrary error descriptions.
            FileHandle.standardError.write(Data("Pacing replay failed: invalid arguments or capture.\n".utf8))
            exit(1)
        }
    }
    private static func run() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let flags: Set<String> = ["--scenario", "--input", "--output", "--capture-output", "--evaluation-output"]
        guard arguments.count.isMultiple(of: 2) else { throw ReplayError.arguments }
        var supplied = Set<String>()
        for i in stride(from: 0, to: arguments.count, by: 2) {
            guard flags.contains(arguments[i]), supplied.insert(arguments[i]).inserted,
                  !arguments[i + 1].hasPrefix("--") else { throw ReplayError.arguments }
        }
        guard !(supplied.contains("--scenario") && supplied.contains("--input")) else { throw ReplayError.arguments }
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        let snapshot: PacingCaptureSnapshot, name: String
        if let input = value("--input") {
            let data = try Data(contentsOf: URL(fileURLWithPath: input))
            guard data.count <= 128 * 1024 * 1024 else { throw ReplayError.capture }
            let shape = try JSONDecoder().decode(CaptureShape.self, from: data)
            if shape.pacingCapture?.schemaVersion == 1,
               let wrapped = try? JSONDecoder().decode(CaptureEnvelope.self, from: data), let capture = wrapped.pacingCapture { snapshot = capture }
            else if shape.schemaVersion == 1, let direct = try? JSONDecoder().decode(PacingCaptureSnapshot.self, from: data) { snapshot = direct }
            else { throw ReplayError.capture }
            name = "local capture"
        } else {
            let scenario = value("--scenario") ?? "perfect"
            snapshot = try replay(scenario)
            name = scenario
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let result = PacingRunEvaluation.evaluate(snapshot)
        let summary = ReplaySummary(source: name, snapshot: snapshot, result: result)
        if let output = value("--output") { try encoder.encode(summary).write(to: URL(fileURLWithPath: output), options: .atomic) }
        else { FileHandle.standardOutput.write(try encoder.encode(summary)); FileHandle.standardOutput.write(Data("\n".utf8)) }
        if let output = value("--capture-output") { try encoder.encode(snapshot).write(to: URL(fileURLWithPath: output), options: .atomic) }
        if let output = value("--evaluation-output") { try encoder.encode(result).write(to: URL(fileURLWithPath: output), options: .atomic) }
    }
    private static func replay(_ scenario: String) throws -> PacingCaptureSnapshot {
        let names = ["perfect", "half-delivery", "censored", "explicit-zero", "truncated", "unavailable-reference", "ninety-on-120", "transition", "rtp-wrap", "variable-source"]
        guard names.contains(scenario) else { throw ReplayError.arguments }
        let mobile = scenario == "ninety-on-120"
        let reference = PacingCadenceReference(kind: scenario == "unavailable-reference" ? .unavailable : mobile ? .quantized : .continuous,
            slotSeconds: mobile ? 1.0 / 120 : nil, inferred: mobile, feasible: scenario != "unavailable-reference")
        let plan = PacingCapturePlan(displayCase: mobile ? .iPadPro : .externalAdaptiveSyncMac, reference: reference,
            kind: scenario == "transition" ? .transition : scenario == "variable-source" ? .variableSource : .steady,
            budgets: .init(frameRecords: scenario == "truncated" ? 256 : 65_536))
        var state = PacingCaptureState(plan: plan)
        let start = 10.0
        state.beginEpoch(at: start)
        let traits = mobile ? PacingDisplayTraits(maximumFramesPerSecond: 120) :
            PacingDisplayTraits(minimumRefreshInterval: 1.0 / 144, maximumRefreshInterval: 1.0 / 30, updateGranularity: 0, fullScreen: true)
        state.runtime(.init(seconds: start, kind: .display, display: traits))
        state.runtime(.init(seconds: start, kind: .power, lowPowerMode: false))
        state.runtime(.init(seconds: start, kind: .thermal, thermalState: 0))
        let rates: [(rate: Double, duration: Double)] = scenario == "transition" ? [(60, 270), (120, 122), (60, 152)] :
            [(mobile ? 90 : scenario == "half-delivery" || scenario == "censored" ? 120 : 60, 421)]
        var id: UInt64 = 0, ticks: UInt64 = scenario == "rtp-wrap" ? UInt64(UInt32.max) - 1_000 : 0
        var observed = start
        outer: for phase in rates {
            state.runtime(.init(seconds: observed, kind: .phase))
            let count = Int(phase.rate * phase.duration)
            for _ in 0..<count {
                // A deliberately broad three-period source cannot simply follow a
                // two-second median that flips between a commensurate two-rate cycle.
                let rate = scenario == "variable-source" ? [120.0, 60.0, 30.0][Int(id % 3)] : phase.rate
                guard let frame = state.observeSource(hostFrameID: id, rtpTimestamp: UInt32(truncatingIfNeeded: ticks), at: observed,
                    firstPacketSeconds: observed, enqueueSeconds: observed + 0.0001) else { break outer }
                state.admitted(frame, at: observed + 0.0002)
                if scenario != "censored" || id != 20_003 {
                    state.decoded(frame, generation: 1, at: observed + 0.001)
                    if scenario == "half-delivery", !id.isMultiple(of: 2) { state.terminate(frame, reason: .mailboxReplaced) }
                    else if let attempt = state.submitted(frame, renderSubmissionID: id, drawableID: id,
                        selectedLocalSeconds: observed + 0.002, commitLocalSeconds: observed + 0.003) {
                        let presented = mobile ? start + 0.010 + ((observed - start) * 120).rounded() / 120 : observed + 0.010
                        state.gpuCompleted(attempt, at: observed + 0.004, succeeded: true)
                        let zero = scenario == "explicit-zero" && id == 10_003
                        state.presented(attempt, at: zero ? 0 : presented + 1_000, localSeconds: zero ? nil : presented,
                            calibrationUncertaintySeconds: zero ? nil : 0.000001, callbackLocalSeconds: presented + 0.0001)
                    }
                }
                id += 1; ticks += UInt64((90_000 / rate).rounded()); observed += 1 / rate
            }
        }
        return state.capture(at: observed + 0.020, finish: true)
    }
}
