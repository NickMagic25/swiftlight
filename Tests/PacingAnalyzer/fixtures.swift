import Foundation

/// Injected CPU-only data from the actual capture reducer. liveAPIReported is
/// deliberately injected to exercise strict comparison rules; no API/display was used.
@main private struct AnalyzerFixtures {
    private static func fixture(mode: PacingMeasurementMode, repetition: Int, seconds: Double = 421,
                                warmup: Double = 120, jitter: Double = 0, fps: Double = 2,
                                budgets: PacingCaptureBudgets = .init()) -> PacingCaptureSnapshot {
        let plan = PacingCapturePlan(displayCase: .externalAdaptiveSyncMac, mode: mode,
            reference: .init(kind: .continuous, feasible: true), evidenceKind: .liveAPIReported,
            repetition: repetition, warmupSeconds: warmup, requiredEligibleSeconds: 300, budgets: budgets)
        var state = PacingCaptureState(plan: plan)
        state.beginEpoch(at: 10)
        state.runtime(.init(seconds: 10, kind: .display, display: .init(minimumRefreshInterval: 1 / 240,
            maximumRefreshInterval: 1, updateGranularity: 0, maximumFramesPerSecond: 240, fullScreen: true)))
        state.runtime(.init(seconds: 10, kind: .power, lowPowerMode: false))
        state.runtime(.init(seconds: 10, kind: .thermal, thermalState: 0))
        let count = Int(seconds * fps)
        for i in 0..<count {
            let elapsed = Double(i) / fps, observed = 10 + elapsed
            guard let frame = state.observeSource(hostFrameID: UInt64(i),
                rtpTimestamp: UInt32((elapsed * 90_000).rounded()), at: observed,
                firstPacketSeconds: observed, enqueueSeconds: observed + 0.0001) else { break }
            state.admitted(frame, at: observed + 0.0002)
            state.decoded(frame, generation: 7, at: observed + 0.001)
            if let attempt = state.submitted(frame, renderSubmissionID: UInt64(i), drawableID: UInt64(i),
                selectedLocalSeconds: observed + 0.002, commitLocalSeconds: observed + 0.003) {
                let presented = observed + 0.05 + (i.isMultiple(of: 2) ? jitter : -jitter)
                state.gpuCompleted(attempt, at: observed + 0.004, succeeded: true)
                state.presented(attempt, at: presented + 1_000, localSeconds: presented,
                    calibrationUncertaintySeconds: 0.00001, callbackLocalSeconds: presented + 0.0001)
            }
        }
        return state.capture(at: 10 + seconds + 0.1, finish: true)
    }
    static func main() throws {
        guard CommandLine.arguments.count == 2 || CommandLine.arguments.count == 3 else { exit(2) }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        func save(_ snapshot: PacingCaptureSnapshot, _ name: String) throws {
            try encoder.encode(snapshot).write(to: directory.appendingPathComponent(name + ".json"), options: .withoutOverwriting)
        }
        if CommandLine.arguments.count == 3 {
            guard CommandLine.arguments[2] == "--full-profile" else { exit(2) }
            try save(fixture(mode: .immediate, repetition: 1, fps: 240, budgets: .benchmark240V1), "full-profile-240")
            return
        }
        for repetition in 1...3 {
            try save(fixture(mode: .immediate, repetition: repetition), "drop-immediate-\(repetition)")
            for mode in [PacingMeasurementMode.immediate, .displayLink, .experimentalSourcePaced] {
                try save(fixture(mode: mode, repetition: repetition, jitter: mode == .experimentalSourcePaced ? 0 : 0.025),
                         "build-\(mode.rawValue)-\(repetition)")
            }
        }
        try save(fixture(mode: .immediate, repetition: 1, seconds: 20), "short")
        try save(fixture(mode: .immediate, repetition: 1, budgets: .init(frameRecords: 50)), "truncated")
        try save(fixture(mode: .immediate, repetition: 1, warmup: 0), "short-warmup")
    }
}
