import Foundation

public struct PacingRTPObservation: Equatable, Sendable {
    public let unwrappedTicks: UInt64
    public let discontinuity: Bool
}

/// Unwraps only a declared host-RTP schedule. It does not establish capture-clock provenance.
public struct PacingRTPUnwrapper: Sendable {
    private var previous: UInt32?
    private var ticks: UInt64 = 0
    public init() {}
    public mutating func observe(_ timestamp: UInt32) -> PacingRTPObservation {
        defer { previous = timestamp }
        guard let previous else {
            ticks = UInt64(timestamp)
            return .init(unwrappedTicks: ticks, discontinuity: false)
        }
        let delta = timestamp &- previous
        let sum = ticks.addingReportingOverflow(UInt64(delta))
        guard delta > 0, delta < 0x8000_0000, !sum.overflow else {
            ticks = UInt64(timestamp)
            return .init(unwrappedTicks: ticks, discontinuity: true)
        }
        ticks = sum.partialValue
        return .init(unwrappedTicks: ticks, discontinuity: false)
    }
}

public enum PacingEvaluationReason: String, Codable, CaseIterable, Sendable {
    case unfinishedCapture, truncatedCapture, invalidClock, invalidPlan, counterOverflow
    case unknownGeneration, duplicateIdentity, invalidPresentationAttempt
    case unavailableSource, inconsistentSource, unavailableReference, outOfRange
    case insufficientEligibleWindow, insufficientCadenceWindow, incompleteTransition
    case cadenceBelowTarget, coverageBelowTarget, unavailableLatency, latencyRegression
    case missingRepetitions, unmatchedConditions, incompatibleRuns, inconsistentRuns
    case experimentalEvidenceMissing, baselineFailureNotDemonstrated, prescribedWindowIncomplete
    case lowPowerModeEnabled, thermalNotNominal, fullscreenRequired, displayConditionsChanged, displayCohortMismatch
}

public struct PacingIDSpan: Codable, Equatable, Sendable {
    public let sessionEpoch: UInt64
    public let generation: UInt64?
    public let firstHostFrameID: UInt64
    public let lastHostFrameID: UInt64
    public let observedFrames: UInt64
    public let intendedFrames: UInt64
}

public struct PacingAccounting: Codable, Sendable {
    public var intendedFrames: UInt64 = 0
    public var observedFrames: UInt64 = 0
    public var admittedFrames: UInt64 = 0
    public var decodedFrames: UInt64 = 0
    public var repeatPresentations: UInt64 = 0
    public var zeroPresentationReports: UInt64 = 0
    public var terminals: [PacingTerminalOutcome: UInt64] = [:]
    public var spans: [PacingIDSpan] = []
    public var terminalFrames: UInt64 {
        terminals.values.reduce(0) { partial, value in
            let sum = partial.addingReportingOverflow(value)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
    }
    public var coverage: Double? {
        intendedFrames == 0 ? nil : Double(terminals[.presented, default: 0]) / Double(intendedFrames)
    }
}

public struct PacingLatencyPopulation: Codable, Sendable {
    /// Sorted, finite, nonnegative same-frame durations, in seconds. Missing samples are not zeros.
    public let samples: [Double]
    public let missingSamples: Int
    public init(samples: [Double] = [], missingSamples: Int = 0) {
        self.samples = samples.filter { $0.isFinite && $0 >= 0 }.sorted()
        self.missingSamples = missingSamples
    }
    public var medianSeconds: Double? { quantile(0.5) }
    public var p99Seconds: Double? { quantile(0.99) }
    private func quantile(_ probability: Double) -> Double? {
        guard !samples.isEmpty else { return nil }
        let position = Double(samples.count - 1) * probability
        let low = Int(position), high = min(low + 1, samples.count - 1)
        return samples[low] + (samples[high] - samples[low]) * (position - Double(low))
    }
}

public enum PacingLatencyStage: String, Codable, CaseIterable, Sendable {
    case firstPacketToPresentation, receiveToEnqueue, enqueueToDecodeComplete
    case decodeCompleteToSelection, selectionToCommit, commitToGPUComplete, commitToPresentation
}
public struct PacingLatencyEvaluation: Codable, Sendable {
    public var populations: [PacingLatencyStage: PacingLatencyPopulation] = [:]
    public var firstPacketToPresentation: PacingLatencyPopulation {
        populations[.firstPacketToPresentation] ?? .init()
    }
}

public struct PacingRuntimeQualification: Codable, Sendable {
    /// Nil means unobserved, not the matched-plan default.
    public let lowPowerModeKnownOff: Bool?
    public let thermalKnownNominal: Bool?
    public let macKnownFullScreen: Bool?
    public var contradictsPlan: Bool {
        lowPowerModeKnownOff == false || thermalKnownNominal == false || macKnownFullScreen == false
    }
}

/// Recorded state at an epoch's first eligible scoring instant. Missing traits and
/// individual missing fields remain unknown; the evaluator never supplies defaults.
public struct PacingDisplayCohortObservation: Codable, Sendable {
    public let epochIndex: Int
    public let qualifiedAtSeconds: Double
    public let traits: PacingDisplayTraits?
}

public struct PacingEpochEvaluation: Codable, Sendable {
    public let index: Int
    public let sessionEpoch: UInt64
    public let generation: UInt64?
    public let firstFrameIndex: Int
    public let lastFrameIndex: Int
    public let startSeconds: Double
    public let endSeconds: Double
    public let fittedPeriodSeconds: Double?
    public let consistentPairFraction: Double?
    public let steadyRateEligible: Bool
    public let sourceReferenceAvailable: Bool
    public let referenceFeasible: Bool
    public let referenceQualifiedAtSeconds: Double?
    public let outOfRange: Bool
    public let eligibleSeconds: Double
    public let cadenceScore: Double?
    /// Descriptive RTP-spacing view alongside a quantized reference; never an activation criterion.
    public let rawSourceCadenceScore: Double?
    public let evaluatedCadenceSeconds: Double
    public let recoverySeconds: Double?
    public let intendedVersusSourceDeviationSeconds: [Double]
    public let accounting: PacingAccounting
    public let latency: PacingLatencyEvaluation
}

public struct PacingRunEvaluation: Codable, Sendable {
    public let plan: PacingCapturePlan
    public let accounting: PacingAccounting
    public let scoredAccounting: PacingAccounting
    public let epochs: [PacingEpochEvaluation]
    public let latency: PacingLatencyEvaluation
    public let runtimeQualification: PacingRuntimeQualification
    public let displayCohorts: [PacingDisplayCohortObservation]
    public let eligibleSeconds: Double
    public let evaluatedCadenceSeconds: Double
    /// Lowest complete 120-second cadence-window score; a shorter replay is descriptive only.
    public let cadenceScore: Double?
    public let rawSourceCadenceScore: Double?
    public let complete: Bool
    public let prescribedWindowComplete: Bool
    public let passesCadence: Bool
    public let reasons: [PacingEvaluationReason]
    public let physicalAcceptanceEstablished = false

    public static func evaluate(_ snapshot: PacingCaptureSnapshot) -> Self {
        var engine = PacingEvaluationEngine(snapshot: snapshot)
        return engine.evaluate()
    }
}

/// Comparisons require an explicit attestation of matched workload/network/power conditions.
/// Even live API-reported evidence does not establish physical scanout or VRR engagement.
public struct PacingExperimentEvaluation: Codable, Sendable {
    public let disposition: PacingExperimentDisposition
    public let displayCase: PacingDisplayCase?
    public let reasons: [PacingEvaluationReason]
    public let physicalAcceptanceEstablished = false
    public static func compare(_ runs: [PacingRunEvaluation], matchedConditionsVerified: Bool = false) -> Self {
        var reasons = Set<PacingEvaluationReason>()
        func result(_ disposition: PacingExperimentDisposition) -> Self {
            .init(disposition: disposition, displayCase: runs.first?.plan.displayCase,
                  reasons: reasons.sorted { $0.rawValue < $1.rawValue })
        }
        guard matchedConditionsVerified else { reasons.insert(.unmatchedConditions); return result(.defer) }
        guard let first = runs.first, first.plan.displayCase != .unclassified else {
            reasons.insert(.incompatibleRuns); return result(.defer)
        }
        guard runs.allSatisfy({ $0.plan.displayCase == first.plan.displayCase &&
            $0.plan.reference == first.plan.reference && $0.plan.kind == first.plan.kind &&
            $0.plan.evidenceKind == first.plan.evidenceKind }) else {
            reasons.insert(.incompatibleRuns); return result(.defer)
        }
        let conditionReasons: Set<PacingEvaluationReason> = [.lowPowerModeEnabled, .thermalNotNominal, .fullscreenRequired, .displayConditionsChanged]
        for run in runs { reasons.formUnion(Set(run.reasons).intersection(conditionReasons)) }
        guard recordedDisplayCohortsAgree(runs) else {
            reasons.insert(.unmatchedConditions); reasons.insert(.displayCohortMismatch)
            return result(.defer)
        }
        guard runs.allSatisfy({ !$0.runtimeQualification.contradictsPlan && !$0.reasons.contains(.displayConditionsChanged) }) else { return result(.defer) }
        let referencePeriods = first.epochs.filter { $0.eligibleSeconds > 0 }.compactMap(\.fittedPeriodSeconds)
        guard !referencePeriods.isEmpty, runs.allSatisfy({ run in
            let periods = run.epochs.filter { $0.eligibleSeconds > 0 }.compactMap(\.fittedPeriodSeconds)
            return periods.count == referencePeriods.count && zip(periods, referencePeriods).allSatisfy { pair in
                abs(pair.0 - pair.1) <= pair.1 * 0.25
            }
        }) else { reasons.insert(.incompatibleRuns); return result(.defer) }
        func repetitions(_ mode: PacingMeasurementMode) -> [PacingRunEvaluation]? {
            let selected = runs.filter { $0.plan.mode == mode }.sorted { $0.plan.repetition < $1.plan.repetition }
            guard selected.count == 3, selected.map(\.plan.repetition) == [1, 2, 3] else { return nil }
            return selected
        }
        let baselines = [PacingMeasurementMode.immediate, .displayLink].compactMap(repetitions)
        for baseline in baselines where baseline.allSatisfy({ $0.prescribedWindowComplete && $0.passesCadence }) {
            return result(.drop)
        }
        guard baselines.count == 2 else { reasons.insert(.missingRepetitions); return result(.defer) }
        guard baselines.flatMap({ $0 }).allSatisfy(\.prescribedWindowComplete) else {
            reasons.insert(.prescribedWindowIncomplete); return result(.defer)
        }
        guard baselines.allSatisfy({ $0.allSatisfy { !$0.passesCadence } }) else {
            reasons.insert(.inconsistentRuns); return result(.defer)
        }
        guard let experimental = repetitions(.experimentalSourcePaced) else {
            reasons.insert(.experimentalEvidenceMissing); return result(.defer)
        }
        guard experimental.allSatisfy({ $0.prescribedWindowComplete && $0.passesCadence }) else {
            reasons.insert(.inconsistentRuns); return result(.defer)
        }
        let immediate = baselines[0]
        for (base, candidate) in zip(immediate, experimental) {
            let baseEpochs = base.epochs.filter { $0.eligibleSeconds > 0 }
            let candidateEpochs = candidate.epochs.filter { $0.eligibleSeconds > 0 }
            guard baseEpochs.count == candidateEpochs.count else { reasons.insert(.incompatibleRuns); return result(.defer) }
            for (baselineEpoch, candidateEpoch) in zip(baseEpochs, candidateEpochs) {
                guard let period = candidateEpoch.fittedPeriodSeconds, let baselinePeriod = baselineEpoch.fittedPeriodSeconds,
                      abs(baselinePeriod - period) <= period * 0.25 else { reasons.insert(.incompatibleRuns); return result(.defer) }
                let basePopulation = baselineEpoch.latency.firstPacketToPresentation
                let candidatePopulation = candidateEpoch.latency.firstPacketToPresentation
                guard let baseMedian = basePopulation.medianSeconds, let baseP99 = basePopulation.p99Seconds,
                      let candidateMedian = candidatePopulation.medianSeconds, let candidateP99 = candidatePopulation.p99Seconds,
                      basePopulation.missingSamples == 0, candidatePopulation.missingSamples == 0 else {
                    reasons.insert(.unavailableLatency); return result(.defer)
                }
                guard candidateMedian - baseMedian <= period + 1e-9,
                      candidateP99 - baseP99 <= 2 * period + 1e-9,
                      (candidateEpoch.accounting.coverage ?? 0) >= (baselineEpoch.accounting.coverage ?? 0),
                      PacingTerminalOutcome.allCases.filter({ $0 != .presented }).allSatisfy({ outcome in
                          candidateEpoch.accounting.terminals[outcome, default: 0] <= baselineEpoch.accounting.terminals[outcome, default: 0]
                      }) else {
                    reasons.insert(.latencyRegression); return result(.defer)
                }
            }
        }
        return result(.build)
    }

    /// Compare every available value, not only adjacent runs or the first run.
    /// An unknown intermediate observation cannot hide two contradictory known values.
    /// Missing values alone remain explicit external-attestation scope.
    private static func recordedDisplayCohortsAgree(_ runs: [PacingRunEvaluation]) -> Bool {
        var minimum: Double?, maximum: Double?, granularity: Double?
        var maximumFPS: Int?, drawableCount: Int?, fullscreen: Bool?
        func merge<Value: Equatable>(_ observed: Value?, into known: inout Value?) -> Bool {
            guard let observed else { return true }
            if let known { return observed == known }
            known = observed
            return true
        }
        for run in runs {
            for cohort in run.displayCohorts {
                guard let traits = cohort.traits else { continue }
                guard merge(traits.minimumRefreshInterval, into: &minimum),
                      merge(traits.maximumRefreshInterval, into: &maximum),
                      merge(traits.updateGranularity, into: &granularity),
                      merge(traits.maximumFramesPerSecond, into: &maximumFPS),
                      merge(traits.maximumDrawableCount, into: &drawableCount),
                      merge(traits.fullScreen, into: &fullscreen) else { return false }
            }
        }
        // Sparse observations can contradict one another through the range even
        // when no individual optional field was observed twice.
        if let minimum, let maximum, minimum > maximum { return false }
        return true
    }
}

private struct PacingEvaluationEngine {
    struct Key: Hashable { let sourceSequence: Int; let id: UInt64 }
    struct Interval { var start: Double; var end: Double }
    struct Pair { let index: Int; let sourceTime: Double; let period: Double }
    struct Epoch { let indices: [Int]; let ticks: [UInt64?] }
    struct Severity { let start: Double; let end: Double; let value: Double }
    let snapshot: PacingCaptureSnapshot
    var reasons = Set<PacingEvaluationReason>()
    var intervals: [Interval] = []
    var epochForFrame: [Int] = []
    var sourceSequenceForFrame: [Int] = []

    mutating func evaluate() -> PacingRunEvaluation {
        let frames = snapshot.frames
        guard validBounds() else {
            reasons.insert(.invalidPlan)
            reasons.insert(.truncatedCapture)
            return empty()
        }
        epochForFrame = Array(repeating: -1, count: frames.count)
        sourceSequenceForFrame = Array(repeating: -1, count: frames.count)
        if !snapshot.finished { reasons.insert(.unfinishedCapture) }
        if snapshot.stopReason != nil || snapshot.truncatedAfterSeconds != nil { reasons.insert(.truncatedCapture) }
        guard let start = snapshot.startSeconds, let end = snapshot.endSeconds,
              start.isFinite, end.isFinite, start >= 0, end >= start,
              snapshot.runtime.allSatisfy({ $0.seconds.isFinite && $0.seconds >= 0 }),
              frames.allSatisfy({ $0.observedSeconds.isFinite && $0.observedSeconds >= start && $0.observedSeconds <= end }),
              zip(frames, frames.dropFirst()).allSatisfy({ pair in pair.0.observedSeconds <= pair.1.observedSeconds }) else {
            reasons.insert(.invalidClock)
            return empty()
        }
        guard end - start <= snapshot.plan.budgets.maximumDurationSeconds + 1e-9 else {
            reasons.insert(.truncatedCapture); return empty()
        }
        let plan = snapshot.plan
        guard plan.warmupSeconds.isFinite, plan.warmupSeconds >= 0,
              plan.requiredEligibleSeconds.isFinite, plan.requiredEligibleSeconds > 0 else {
            reasons.insert(.invalidPlan); return empty()
        }
        intervals = snapshot.exclusions.compactMap {
            guard $0.startSeconds.isFinite, $0.endSeconds.isFinite, $0.endSeconds >= $0.startSeconds else {
                reasons.insert(.invalidClock); return nil
            }
            return Interval(start: max(start, $0.startSeconds), end: min(end, $0.endSeconds))
        }
        intervals.append(.init(start: start, end: min(end, start + plan.warmupSeconds)))
        let sourceEpochs = makeEpochs()
        for epoch in sourceEpochs {
            if let first = epoch.indices.first { intervals.append(.init(start: frames[first].observedSeconds, end: min(end, frames[first].observedSeconds + 1))) }
        }
        intervals = union(intervals)
        var epochs: [PacingEpochEvaluation] = [], scoredIndices: [Int] = []
        var conditionWindows: [Interval] = []
        var displayCohorts: [PacingDisplayCohortObservation] = []
        var scoringDisplay: PacingDisplayTraits?, hasScoringDisplay = false
        var scores: [Double] = [], rawScores: [Double] = [], eligibleSeconds = 0.0, cadenceWindowComplete = true
        for (number, epoch) in sourceEpochs.enumerated() {
            for index in epoch.indices { epochForFrame[index] = number }
            guard let firstIndex = epoch.indices.first, let lastIndex = epoch.indices.last else { continue }
            let first = frames[firstIndex], last = frames[lastIndex]
            let nextStart = number + 1 < sourceEpochs.count ? frames[sourceEpochs[number + 1].indices[0]].observedSeconds : end
            let fitted = fit(epoch)
            let period = fitted.last
            let epochEnd = min(end, nextStart, last.observedSeconds + (period ?? 0))
            let available = epoch.indices.allSatisfy { frames[$0].provenance == .hostRTP && frames[$0].rtpTimestamp != nil }
            let consistent = fitted.consistency.map { $0 >= 0.95 } ?? false
            let windows = eligibleWindows(from: first.observedSeconds, to: epochEnd)
            conditionWindows.append(contentsOf: windows)
            let scoringStart = windows.first?.start ?? epochEnd
            var reference = referenceFeasibility(at: scoringStart, period: period)
            if !windows.isEmpty {
                let display = traits(at: scoringStart)
                displayCohorts.append(.init(epochIndex: number, qualifiedAtSeconds: scoringStart, traits: display))
                let changedBetweenEpochs = hasScoringDisplay && display != scoringDisplay
                if changedBetweenEpochs || displayCohortChanged(from: scoringStart, to: epochEnd) {
                    reference.feasible = false
                    reasons.insert(.displayConditionsChanged)
                }
                if !hasScoringDisplay { scoringDisplay = display; hasScoringDisplay = true }
            }
            let duration = eligibleDuration(from: first.observedSeconds, to: epochEnd)
            let afterWarmup = epochEnd > start + plan.warmupSeconds + 1e-9
            if afterWarmup && !available { reasons.insert(.unavailableSource) }
            if afterWarmup && available && !consistent { reasons.insert(.inconsistentSource) }
            if afterWarmup && reference.outOfRange { reasons.insert(.outOfRange) }
            if afterWarmup && !reference.feasible && !reference.outOfRange { reasons.insert(.unavailableReference) }
            let eligible = available && consistent && reference.feasible && !reference.outOfRange
            let measurementIndices = epoch.indices.filter { !excluded(frames[$0].observedSeconds) }
            let selected = eligible ? measurementIndices : []
            if selected.contains(where: { frames[$0].generation == nil && frames[$0].terminal == .presented }) {
                reasons.insert(.unknownGeneration)
            }
            scoredIndices.append(contentsOf: selected)
            let cadence = cadence(epoch, fitted: fitted.periods, eligible: eligible)
            let rawScore: Double?
            if plan.reference.kind == .quantized {
                rawScore = self.cadence(epoch, fitted: fitted.periods, eligible: available && consistent,
                    referenceOverride: .init(kind: .continuous)).score
                if let rawScore { rawScores.append(rawScore) }
            } else { rawScore = nil }
            if eligible {
                eligibleSeconds += duration
                if let score = cadence.score { scores.append(score) }
                if duration > 0 && !cadence.fullWindow { cadenceWindowComplete = false }
            }
            epochs.append(.init(index: number, sessionEpoch: first.sessionEpoch, generation: first.generation,
                firstFrameIndex: firstIndex, lastFrameIndex: lastIndex, startSeconds: first.observedSeconds,
                endSeconds: epochEnd, fittedPeriodSeconds: period, consistentPairFraction: fitted.consistency,
                steadyRateEligible: consistent, sourceReferenceAvailable: available,
                referenceFeasible: reference.feasible, referenceQualifiedAtSeconds: windows.first?.start,
                outOfRange: reference.outOfRange,
                eligibleSeconds: eligible ? duration : 0, cadenceScore: cadence.score, rawSourceCadenceScore: rawScore,
                evaluatedCadenceSeconds: cadence.duration, recoverySeconds: cadence.recovery,
                intendedVersusSourceDeviationSeconds: cadence.deviations,
                accounting: account(selected, scored: true), latency: latencies(measurementIndices)))
        }
        let accounting = account(Array(frames.indices), scored: false)
        let scored = account(scoredIndices, scored: true)
        let latency = latencies(Array(frames.indices).filter { !excluded(frames[$0].observedSeconds) })
        let score = scores.min()
        let evaluatedCadenceSeconds = epochs.reduce(0.0) { $0 + $1.evaluatedCadenceSeconds }
        let targetDuration = plan.requiredEligibleSeconds
        let runtime = runtimeQualification(windows: conditionWindows)
        let required = plan.evidenceKind == .liveAPIReported ? max(plan.kind == .transition ? 120 : 300, targetDuration) : targetDuration
        var durationComplete = eligibleSeconds + 1e-9 >= required && evaluatedCadenceSeconds + 1e-9 >= required
        let prescribedDuration = max(plan.kind == .transition ? 120 : 300, targetDuration)
        var prescribed = eligibleSeconds + 1e-9 >= prescribedDuration && evaluatedCadenceSeconds + 1e-9 >= prescribedDuration
        if plan.kind == .transition {
            durationComplete = transitionComplete(epochs, required: required)
            prescribed = transitionComplete(epochs, required: max(120, targetDuration))
            if !durationComplete { reasons.insert(.incompleteTransition) }
        }
        if !durationComplete { reasons.insert(.insufficientEligibleWindow) }
        if !cadenceWindowComplete { reasons.insert(.insufficientCadenceWindow) }
        let integrityFailures: Set<PacingEvaluationReason> = [.unfinishedCapture, .truncatedCapture, .invalidClock,
            .invalidPlan, .counterOverflow, .unknownGeneration, .duplicateIdentity, .invalidPresentationAttempt,
            .unavailableSource, .inconsistentSource, .unavailableReference, .displayConditionsChanged]
        let integrity = reasons.isDisjoint(with: integrityFailures)
        let complete = integrity && durationComplete && score != nil &&
            (plan.evidenceKind == .deterministicReplay || cadenceWindowComplete)
        prescribed = prescribed && integrity && cadenceWindowComplete && score != nil
        if runtime.lowPowerModeKnownOff == false { reasons.insert(.lowPowerModeEnabled) }
        if runtime.thermalKnownNominal == false { reasons.insert(.thermalNotNominal) }
        if runtime.macKnownFullScreen == false { reasons.insert(.fullscreenRequired) }
        prescribed = prescribed && !runtime.contradictsPlan
        let cadencePass = score.map { $0 + 1e-12 >= 0.995 } ?? false
        let coveragePass = scored.coverage.map { $0 + 1e-12 >= 0.995 } ?? false
        if !cadencePass { reasons.insert(.cadenceBelowTarget) }
        if !coveragePass { reasons.insert(.coverageBelowTarget) }
        return .init(plan: plan, accounting: accounting, scoredAccounting: scored, epochs: epochs,
            latency: latency, runtimeQualification: runtime, displayCohorts: displayCohorts, eligibleSeconds: eligibleSeconds,
            evaluatedCadenceSeconds: evaluatedCadenceSeconds, cadenceScore: score, rawSourceCadenceScore: rawScores.min(), complete: complete,
            prescribedWindowComplete: prescribed, passesCadence: complete && cadencePass && coveragePass,
            reasons: reasons.sorted { $0.rawValue < $1.rawValue })
    }

    private func empty() -> PacingRunEvaluation {
        .init(plan: snapshot.plan, accounting: .init(), scoredAccounting: .init(), epochs: [], latency: .init(),
              runtimeQualification: .init(lowPowerModeKnownOff: nil, thermalKnownNominal: nil, macKnownFullScreen: nil),
              displayCohorts: [],
              eligibleSeconds: 0, evaluatedCadenceSeconds: 0, cadenceScore: nil, rawSourceCadenceScore: nil, complete: false, prescribedWindowComplete: false,
              passesCadence: false, reasons: reasons.sorted { $0.rawValue < $1.rawValue })
    }
    /// Codable and public mutable plans can bypass the reducer's normalized initializer.
    /// Validate every input-store count before allocating any per-frame analysis arrays.
    private func validBounds() -> Bool {
        let plan = snapshot.plan, limits = plan.budgets
        let capacities = [(limits.frameRecords, PacingCaptureBudgets.maximumFrameRecords),
                          (limits.pendingJoins, PacingCaptureBudgets.maximumPendingJoins),
                          (limits.dedupKeys, PacingCaptureBudgets.maximumDedupKeys),
                          (limits.presentationAttempts, PacingCaptureBudgets.maximumPresentationAttempts),
                          (limits.metadataEntries, PacingCaptureBudgets.maximumMetadataEntries)]
        guard capacities.allSatisfy({ $0.0 > 0 && $0.0 <= $0.1 }),
              limits.aggregateBins > 0, limits.aggregateBins <= PacingCaptureBudgets.maximumAggregateBins,
              limits.maximumDurationSeconds.isFinite, limits.maximumDurationSeconds > 0,
              limits.maximumDurationSeconds <= PacingCaptureBudgets.maximumDuration,
              plan.joinTimeoutSeconds.isFinite, plan.joinTimeoutSeconds > 0, plan.joinTimeoutSeconds <= 2,
              plan.warmupSeconds.isFinite, plan.warmupSeconds >= 0,
              plan.requiredEligibleSeconds.isFinite, plan.requiredEligibleSeconds > 0,
              snapshot.frames.count <= limits.frameRecords, snapshot.frames.count <= limits.dedupKeys,
              snapshot.presentations.count <= limits.presentationAttempts,
              snapshot.runtime.count <= limits.metadataEntries, snapshot.exclusions.count <= limits.metadataEntries,
              snapshot.runtime.count + snapshot.exclusions.count <= limits.metadataEntries,
              snapshot.aggregates.count <= limits.aggregateBins else { return false }
        return snapshot.frames.lazy.filter { $0.terminal == nil }.count <= limits.pendingJoins
    }
    private func runtimeQualification(windows: [Interval]) -> PacingRuntimeQualification {
        let isMac = snapshot.plan.displayCase == .externalAdaptiveSyncMac || snapshot.plan.displayCase == .macBookProMotion
        let events = snapshot.runtime.enumerated().sorted { a, b in
            a.element.seconds == b.element.seconds ? a.offset < b.offset : a.element.seconds < b.element.seconds
        }.map(\.element)
        var cursor = 0, power: Bool?, thermal: Int?, fullscreen: Bool?
        var powerObserved = false, powerUnknown = false, powerBad = false
        var thermalObserved = false, thermalUnknown = false, thermalBad = false
        var screenObserved = false, screenUnknown = false, screenBad = false
        func update(_ event: PacingRuntimeEvent) {
            if let value = event.lowPowerMode { power = value }
            if let value = event.thermalState { thermal = value }
            if event.kind == .display || event.display != nil { fullscreen = event.display?.fullScreen }
        }
        func observe() {
            if let power { powerObserved = true; powerBad = powerBad || power } else { powerUnknown = true }
            if let thermal { thermalObserved = true; thermalBad = thermalBad || thermal != 0 } else { thermalUnknown = true }
            if isMac {
                if let fullscreen { screenObserved = true; screenBad = screenBad || !fullscreen } else { screenUnknown = true }
            }
        }
        for window in windows {
            while cursor < events.count && events[cursor].seconds <= window.start { update(events[cursor]); cursor += 1 }
            observe()
            while cursor < events.count && events[cursor].seconds < window.end {
                update(events[cursor]); observe(); cursor += 1
            }
        }
        return .init(lowPowerModeKnownOff: powerBad ? false : (powerObserved && !powerUnknown ? true : nil),
            thermalKnownNominal: thermalBad ? false : (thermalObserved && !thermalUnknown ? true : nil),
            macKnownFullScreen: screenBad ? false : (screenObserved && !screenUnknown ? true : nil))
    }
    private func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }; let sorted = values.sorted(), middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
    private func union(_ input: [Interval]) -> [Interval] {
        var result: [Interval] = []
        for interval in input.filter({ $0.end > $0.start }).sorted(by: { $0.start < $1.start }) {
            if let last = result.last, interval.start <= last.end { result[result.count - 1].end = max(last.end, interval.end) }
            else { result.append(interval) }
        }
        return result
    }
    private func excluded(_ seconds: Double) -> Bool { intervals.contains { seconds >= $0.start && seconds < $0.end } }
    private func intersectsExclusion(_ start: Double, _ end: Double) -> Bool {
        intervals.contains { $0.start < end && $0.end > start }
    }
    private func eligibleDuration(from start: Double, to end: Double) -> Double {
        guard end > start else { return 0 }
        return max(0, end - start - intervals.reduce(0) { $0 + max(0, min(end, $1.end) - max(start, $1.start)) })
    }
    private func eligibleWindows(from start: Double, to end: Double) -> [Interval] {
        guard end > start else { return [] }
        var result: [Interval] = [], cursor = start
        for exclusion in intervals where exclusion.end > start && exclusion.start < end {
            if exclusion.start > cursor { result.append(.init(start: cursor, end: min(end, exclusion.start))) }
            cursor = max(cursor, exclusion.end)
            if cursor >= end { break }
        }
        if cursor < end { result.append(.init(start: cursor, end: end)) }
        return result
    }

    private mutating func makeEpochs() -> [Epoch] {
        let frames = snapshot.frames
        var groups: [Epoch] = [], indices: [Int] = [], ticks: [UInt64?] = [], unwrap = PacingRTPUnwrapper()
        var knownGeneration: UInt64?
        for index in frames.indices {
            let frame = frames[index]
            let conflictingGeneration = frame.generation.map { generation in knownGeneration.map { $0 != generation } ?? false } ?? false
            let boundary = indices.last.map { frames[$0].sessionEpoch != frame.sessionEpoch || conflictingGeneration ||
                frame.hostFrameID <= frames[$0].hostFrameID || frame.provenance != frames[$0].provenance } ?? false
            if boundary {
                groups.append(.init(indices: indices, ticks: ticks)); indices = []; ticks = []; unwrap = .init()
                knownGeneration = nil
            }
            if let generation = frame.generation { knownGeneration = generation }
            let observation = frame.rtpTimestamp.map { unwrap.observe($0) }
            if observation?.discontinuity == true && !indices.isEmpty {
                groups.append(.init(indices: indices, ticks: ticks)); indices = []; ticks = []
            }
            indices.append(index); ticks.append(observation?.unwrappedTicks)
        }
        if !indices.isEmpty { groups.append(.init(indices: indices, ticks: ticks)) }
        for (sequence, group) in groups.enumerated() {
            for index in group.indices { sourceSequenceForFrame[index] = sequence }
        }
        return groups.flatMap(splitRates)
    }
    private func sourcePairs(_ epoch: Epoch) -> [Pair] {
        guard epoch.indices.count > 1, let firstTick = epoch.ticks.first ?? nil else { return [] }
        return (1..<epoch.indices.count).compactMap { position in
            let previous = snapshot.frames[epoch.indices[position - 1]], current = snapshot.frames[epoch.indices[position]]
            guard current.hostFrameID > previous.hostFrameID, current.hostFrameID - previous.hostFrameID == 1,
                  let a = epoch.ticks[position - 1], let b = epoch.ticks[position], b > a else { return nil }
            return .init(index: position, sourceTime: Double(b - firstTick) / 90_000, period: Double(b - a) / 90_000)
        }
    }
    private func splitRates(_ epoch: Epoch) -> [Epoch] {
        let pairs = sourcePairs(epoch)
        guard let last = pairs.last, last.sourceTime >= 1,
              var period = median(pairs.filter { $0.sourceTime <= 1 + 1e-9 }.map(\.period)) else { return [epoch] }
        var boundaries = [0], stable: [Pair] = [], candidate: [Pair] = []
        for pair in pairs {
            let changed = max(pair.period / period, period / pair.period) >= 1.5 - 1e-9
            if changed {
                if let first = candidate.first, max(pair.period / first.period, first.period / pair.period) >= 1.5 {
                    candidate.removeAll(keepingCapacity: true)
                }
                candidate.append(pair)
                if let first = candidate.first, pair.sourceTime - first.sourceTime >= 1 - 1e-9 {
                    boundaries.append(first.index)
                    period = median(candidate.map(\.period)) ?? pair.period
                    stable = candidate; candidate.removeAll(keepingCapacity: true)
                }
            } else {
                candidate.removeAll(keepingCapacity: true)
                stable.append(pair); stable.removeAll { pair.sourceTime - $0.sourceTime > 2 }
                if pair.sourceTime >= 1 { period = median(stable.map(\.period)) ?? period }
            }
        }
        boundaries.append(epoch.indices.count)
        return zip(boundaries, boundaries.dropFirst()).map { a, b in
            .init(indices: Array(epoch.indices[a..<b]), ticks: Array(epoch.ticks[a..<b]))
        }
    }
    private func fit(_ epoch: Epoch) -> (last: Double?, consistency: Double?, periods: [Double?]) {
        let pairs = sourcePairs(epoch)
        var periods = Array<Double?>(repeating: nil, count: epoch.indices.count)
        guard let last = pairs.last, last.sourceTime >= 1 - 1e-9,
              let initial = median(pairs.filter { $0.sourceTime <= 1 + 1e-9 }.map(\.period)) else { return (nil, nil, periods) }
        var window: [Pair] = [], consistent = 0, period = initial
        for pair in pairs {
            window.append(pair); window.removeAll { pair.sourceTime - $0.sourceTime > 2 }
            if pair.sourceTime >= 1 { period = median(window.map(\.period)) ?? initial }
            periods[pair.index] = period
            if abs(pair.period - period) <= period * 0.25 + 1e-12 { consistent += 1 }
        }
        var carried = initial
        for position in periods.indices { if let value = periods[position] { carried = value } else { periods[position] = carried } }
        return (period, Double(consistent) / Double(pairs.count), periods)
    }

    private func traits(at seconds: Double) -> PacingDisplayTraits? {
        var latest: PacingRuntimeEvent?
        for event in snapshot.runtime where event.seconds <= seconds && (event.kind == .display || event.display != nil) {
            if latest == nil || event.seconds >= latest!.seconds { latest = event }
        }
        return latest?.display
    }
    private func displayCohortChanged(from start: Double, to end: Double) -> Bool {
        let initial = traits(at: start)
        return snapshot.runtime.contains { event in
            event.seconds > start && event.seconds < end && (event.kind == .display || event.display != nil) && event.display != initial
        }
    }
    private func referenceFeasibility(at seconds: Double, period: Double?) -> (feasible: Bool, outOfRange: Bool) {
        guard let period, period.isFinite, period > 0 else { return (false, false) }
        let reference = snapshot.plan.reference, display = traits(at: seconds)
        // Absent mobile traits remain absent. Present but malformed traits cannot
        // become a feasible reference merely because an external flag was set.
        if let minimum = display?.minimumRefreshInterval, !minimum.isFinite || minimum <= 0 { return (false, false) }
        if let maximum = display?.maximumRefreshInterval, !maximum.isFinite || maximum <= 0 { return (false, false) }
        if let granularity = display?.updateGranularity, !granularity.isFinite || granularity < 0 { return (false, false) }
        if let maximumFPS = display?.maximumFramesPerSecond, maximumFPS <= 0 { return (false, false) }
        if let minimum = display?.minimumRefreshInterval, let maximum = display?.maximumRefreshInterval,
           maximum < minimum { return (false, false) }
        var outOfRange = false
        if let minimum = display?.minimumRefreshInterval, let maximum = display?.maximumRefreshInterval,
           minimum.isFinite, maximum.isFinite, minimum > 0, maximum >= minimum {
            outOfRange = period < minimum - 1e-9 || period > maximum + 1e-9
        } else if let maximumFPS = display?.maximumFramesPerSecond, maximumFPS > 0 {
            outOfRange = 1 / period > Double(maximumFPS) + 1e-6
        }
        guard reference.feasible, snapshot.plan.displayCase != .unclassified else { return (false, outOfRange) }
        switch reference.kind {
        case .unavailable: return (false, outOfRange)
        case .continuous:
            let mac = snapshot.plan.displayCase == .externalAdaptiveSyncMac || snapshot.plan.displayCase == .macBookProMotion
            guard mac, display?.updateGranularity == 0, let minimum = display?.minimumRefreshInterval,
                  let maximum = display?.maximumRefreshInterval, minimum > 0, maximum >= minimum else { return (false, outOfRange) }
            return (!outOfRange, outOfRange)
        case .quantized:
            guard let slot = reference.slotSeconds, slot.isFinite, slot > 0 else { return (false, outOfRange) }
            let mobile = snapshot.plan.displayCase == .iPadPro || snapshot.plan.displayCase == .iPhoneProMotion
            if mobile && !reference.inferred { return (false, outOfRange) }
            return (!outOfRange && period >= slot - 1e-9, outOfRange || period < slot - 1e-9)
        case .intentionallyRetimed:
            return (snapshot.plan.mode == .experimentalSourcePaced && !outOfRange, outOfRange)
        }
    }
    private func positiveAttempt(_ index: Int) -> PacingPresentationRecord? {
        let frame = snapshot.frames[index]
        guard frame.terminal == .presented, let attempt = frame.firstPositiveAttempt,
              snapshot.presentations.indices.contains(attempt) else { return nil }
        let value = snapshot.presentations[attempt]
        guard value.frameIndex == index, !value.explicitZero, !value.gpuFailed,
              let presented = value.presentedSeconds, presented.isFinite, presented > 0 else { return nil }
        return value
    }
    private mutating func account(_ indices: [Int], scored: Bool) -> PacingAccounting {
        var result = PacingAccounting(), seen = Set<Key>(), knownIdentities = Set<PacingFrameIdentity>(), previous: Int?
        var spanFirst: Int?, spanLast: Int?, spanCount: UInt64 = 0
        var spanGeneration: UInt64?
        func span() -> PacingIDSpan? {
            guard let first = spanFirst, let last = spanLast else { return nil }
            let a = snapshot.frames[first], b = snapshot.frames[last]
            let difference = b.hostFrameID - a.hostFrameID
            guard difference < UInt64.max else { return nil }
            return .init(sessionEpoch: a.sessionEpoch, generation: spanGeneration, firstHostFrameID: a.hostFrameID,
                         lastHostFrameID: b.hostFrameID, observedFrames: spanCount, intendedFrames: difference + 1)
        }
        func add(_ amount: UInt64, to value: inout UInt64) {
            let sum = value.addingReportingOverflow(amount)
            if sum.overflow { reasons.insert(.counterOverflow); value = UInt64.max } else { value = sum.partialValue }
        }
        for index in indices {
            let frame = snapshot.frames[index]
            let key = Key(sourceSequence: sourceSequenceForFrame[index], id: frame.hostFrameID)
            if let identity = frame.identity, !knownIdentities.insert(identity).inserted { reasons.insert(.duplicateIdentity); continue }
            guard seen.insert(key).inserted else { reasons.insert(.duplicateIdentity); continue }
            let connected = previous.map { sourceSequenceForFrame[$0] == sourceSequenceForFrame[index] &&
                frame.hostFrameID > snapshot.frames[$0].hostFrameID &&
                (!scored || (epochForFrame[$0] == epochForFrame[index] && !intersectsExclusion(snapshot.frames[$0].observedSeconds, frame.observedSeconds))) } ?? false
            if !connected {
                if let value = span() { result.spans.append(value) }
                spanFirst = index; spanCount = 0; spanGeneration = frame.generation
            }
            if frame.generation != spanGeneration { spanGeneration = nil }
            spanLast = index; spanCount += 1
            add(1, to: &result.observedFrames); add(1, to: &result.intendedFrames)
            if connected, let previous {
                let missing = frame.hostFrameID - snapshot.frames[previous].hostFrameID - 1
                add(missing, to: &result.intendedFrames)
                var total = result.terminals[.missingBeforeDecode, default: 0]; add(missing, to: &total)
                result.terminals[.missingBeforeDecode] = total
            }
            if frame.admitted { add(1, to: &result.admittedFrames) }
            if frame.decoded { add(1, to: &result.decodedFrames) }
            add(frame.repeatPresentations, to: &result.repeatPresentations)
            add(frame.zeroPresentationReports, to: &result.zeroPresentationReports)
            var terminal = frame.terminal ?? .unknown
            if terminal == .presented && positiveAttempt(index) == nil {
                terminal = .unknown; reasons.insert(.invalidPresentationAttempt)
            }
            var total = result.terminals[terminal, default: 0]; add(1, to: &total); result.terminals[terminal] = total
            previous = index
        }
        if let value = span() { result.spans.append(value) }
        return result
    }

    private mutating func cadence(_ epoch: Epoch, fitted: [Double?], eligible: Bool,
                                  referenceOverride: PacingCadenceReference? = nil) ->
        (score: Double?, duration: Double, fullWindow: Bool, recovery: Double?, deviations: [Double]) {
        guard eligible, let firstIndex = epoch.indices.first, let firstTick = epoch.ticks.first ?? nil else { return (nil, 0, false, nil, []) }
        let reference = referenceOverride ?? snapshot.plan.reference
        let tolerance = reference.kind == .quantized ? max(0.0005, (reference.slotSeconds ?? 0) / 2) : 0.0005
        var severity: [[Severity]] = [], current: [Severity] = []
        var errors: [(time: Double, value: Double)] = [], errorHead = 0, errorSum = 0.0
        var previous: Int?, previousPosition: Int?, recovery: Double?, deviations: [Double] = []
        var coverageHead = 0
        for (position, index) in epoch.indices.enumerated() {
            let frame = snapshot.frames[index]
            guard let attempt = positiveAttempt(index), let presented = attempt.presentedSeconds else { continue }
            if let scheduled = frame.intendedScheduleSeconds, scheduled.isFinite, let tick = epoch.ticks[position] {
                if let firstSchedule = snapshot.frames[firstIndex].intendedScheduleSeconds, firstSchedule.isFinite {
                    deviations.append((scheduled - firstSchedule) - Double(tick - firstTick) / 90_000)
                }
            }
            defer { previous = index; previousPosition = position }
            guard let prior = previous, let priorPosition = previousPosition,
                  let previousPresented = positiveAttempt(prior)?.presentedSeconds else { continue }
            let priorFrame = snapshot.frames[prior]
            let duration = presented - previousPresented
            guard duration.isFinite, duration > 0 else { reasons.insert(.invalidClock); continue }
            var intended: Double?
            if let a = epoch.ticks[priorPosition], let b = epoch.ticks[position], b > a {
                switch reference.kind {
                case .continuous: intended = Double(b - a) / 90_000
                case .quantized:
                    if let slot = reference.slotSeconds {
                        intended = (Double(b - firstTick) / 90_000 / slot).rounded() * slot -
                            (Double(a - firstTick) / 90_000 / slot).rounded() * slot
                    }
                case .intentionallyRetimed:
                    if let a = priorFrame.intendedScheduleSeconds, let b = frame.intendedScheduleSeconds { intended = b - a }
                case .unavailable: break
                }
            }
            guard let intended, intended.isFinite, intended > 0 else { reasons.insert(.unavailableReference); continue }
            let gap = frame.hostFrameID <= priorFrame.hostFrameID || frame.hostFrameID - priorFrame.hostFrameID != 1
            let excludedPair = intersectsExclusion(priorFrame.observedSeconds, frame.observedSeconds) || excluded(priorFrame.observedSeconds) || excluded(frame.observedSeconds)
            if excludedPair {
                if !current.isEmpty { severity.append(current); current = [] }
                errors.removeAll(keepingCapacity: true); errorHead = 0; errorSum = 0
                continue
            }
            let error = gap ? 0 : abs(duration - intended)
            errors.append((presented, error)); errorSum += error
            while errorHead < errors.count && errors[errorHead].time < presented - 1 {
                errorSum -= errors[errorHead].value; errorHead += 1
            }
            let meanError = errorSum / Double(errors.count - errorHead)
            let value = gap ? 1 : min(1, max(0, (meanError - tolerance) / intended))
            current.append(.init(start: previousPresented, end: presented, value: value))
            while coverageHead < position && snapshot.frames[epoch.indices[coverageHead]].observedSeconds < frame.observedSeconds - 1 - 1e-9 { coverageHead += 1 }
            let windowFirst = snapshot.frames[epoch.indices[coverageHead]]
            let fullRecoveryWindow = frame.observedSeconds - snapshot.frames[firstIndex].observedSeconds >= 1 - 1e-9 &&
                frame.observedSeconds - windowFirst.observedSeconds >= 1 - (fitted[position] ?? 0) - 1e-9
            if recovery == nil, fullRecoveryWindow, !gap, meanError <= tolerance,
               !intersectsExclusion(windowFirst.observedSeconds, frame.observedSeconds),
               frame.hostFrameID >= windowFirst.hostFrameID {
                let intendedCount = frame.hostFrameID - windowFirst.hostFrameID + 1
                let positives = epoch.indices[coverageHead...position].reduce(0) { $0 + (positiveAttempt($1) == nil ? 0 : 1) }
                if intendedCount > 0 && Double(positives) / Double(intendedCount) >= 0.995 {
                    recovery = frame.observedSeconds - snapshot.frames[firstIndex].observedSeconds
                }
            }
        }
        if !current.isEmpty { severity.append(current) }
        var duration = 0.0
        for segment in severity {
            for interval in segment { duration += interval.end - interval.start }
        }
        var worst: Double?, fullWindow = false
        for segment in severity {
            guard let first = segment.first, let last = segment.last else { continue }
            let span = last.end - first.start
            if span >= 120 - 1e-9 {
                fullWindow = true
                let lowerBound: Double = first.start + 120.0 - 1e-9
                let upperBound: Double = last.end + 1e-9
                var endpoints: [Double] = []
                for interval in segment {
                    let end: Double = interval.end
                    let shiftedStart: Double = interval.start + 120.0
                    if end >= lowerBound && end <= upperBound { endpoints.append(end) }
                    if shiftedStart >= lowerBound && shiftedStart <= upperBound { endpoints.append(shiftedStart) }
                }
                var prefix = [0.0]
                for interval in segment { prefix.append(prefix.last! + (interval.end - interval.start) * interval.value) }
                func integral(_ time: Double) -> Double {
                    var low = 0, high = segment.count
                    while low < high { let middle = (low + high) / 2; if segment[middle].end <= time { low = middle + 1 } else { high = middle } }
                    guard low < segment.count else { return prefix.last! }
                    return prefix[low] + max(0, time - segment[low].start) * segment[low].value
                }
                for end in endpoints {
                    let score = 1 - (integral(end) - integral(end - 120)) / 120
                    worst = min(worst ?? 1, max(0, min(1, score)))
                }
            } else if snapshot.plan.evidenceKind == .deterministicReplay && span > 0 {
                let loss = segment.reduce(0.0) { $0 + ($1.end - $1.start) * $1.value }
                worst = min(worst ?? 1, max(0, min(1, 1 - loss / span)))
            }
        }
        return (worst, duration, fullWindow, recovery, deviations)
    }

    private func transitionComplete(_ epochs: [PacingEpochEvaluation], required: Double) -> Bool {
        let selected = epochs.filter { $0.eligibleSeconds > 0 }
        guard selected.count >= 3, selected.allSatisfy({ $0.eligibleSeconds + 1e-9 >= required &&
            $0.evaluatedCadenceSeconds + 1e-9 >= required && $0.recoverySeconds != nil }),
              let first = selected.first?.fittedPeriodSeconds, let last = selected.last?.fittedPeriodSeconds,
              abs(first - last) <= first * 0.25 else { return false }
        return selected.dropFirst().dropLast().contains { epoch in
            epoch.fittedPeriodSeconds.map { max($0 / first, first / $0) >= 1.5 - 1e-9 } ?? false
        }
    }
    private func latencies(_ indices: [Int]) -> PacingLatencyEvaluation {
        var values: [PacingLatencyStage: [Double]] = [:], missing: [PacingLatencyStage: Int] = [:]
        for index in indices where snapshot.frames[index].terminal == .presented {
            let frame = snapshot.frames[index], attempt = positiveAttempt(index)
            let calibrated = attempt?.calibrationUncertaintySeconds.map { $0.isFinite && $0 >= 0 && $0 <= 0.001 } ?? false
            func interval(_ start: Double?, _ end: Double?) -> Double? {
                guard let start, let end, start.isFinite, end.isFinite, start >= 0, end >= start else { return nil }
                return end - start
            }
            let samples: [PacingLatencyStage: Double?] = [
                .firstPacketToPresentation: calibrated ? interval(frame.firstPacketSeconds, attempt?.presentedLocalSeconds) : nil,
                .receiveToEnqueue: interval(frame.firstPacketSeconds, frame.enqueueSeconds),
                .enqueueToDecodeComplete: interval(frame.enqueueSeconds, frame.decodeCompleteSeconds),
                .decodeCompleteToSelection: interval(frame.decodeCompleteSeconds, attempt?.selectedLocalSeconds),
                .selectionToCommit: interval(attempt?.selectedLocalSeconds, attempt?.commitLocalSeconds),
                .commitToGPUComplete: interval(attempt?.commitLocalSeconds, attempt?.gpuCompleteLocalSeconds),
                .commitToPresentation: calibrated ? interval(attempt?.commitLocalSeconds, attempt?.presentedLocalSeconds) : nil]
            for stage in PacingLatencyStage.allCases {
                if let value = samples[stage] ?? nil { values[stage, default: []].append(value) }
                else { missing[stage, default: 0] += 1 }
            }
        }
        var result = PacingLatencyEvaluation()
        for stage in PacingLatencyStage.allCases { result.populations[stage] = .init(samples: values[stage] ?? [], missingSamples: missing[stage, default: 0]) }
        return result
    }
}
