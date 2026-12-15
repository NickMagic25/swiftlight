/// Evidence required before replaying the experimental non-display-link playout policy.
/// These inputs come from complete matched measurements on the target display, not
/// from a device name, nominal refresh rate, simulator, or regular timestamps alone.
public struct ExperimentalPacingEligibility: Equatable, Sendable {
    public enum PresentationOwner: String, Sendable {
        case standaloneImmediate, cametalDisplayLink
    }
    public enum Reason: String, Sendable {
        case eligible, notOptedIn, awaitingEvidence, measurementsIncomplete
        case targetDisplayUnmeasured, existingModeSufficient, measuredDecisionDeferred
        case sourceUnavailable, sourceIneligible, referenceUnavailable
        case unsupportedDisplayCase, requiresFullscreen, invalidDisplayTraits
        case requiresContinuousVariableDisplay, sourceOutOfRange, invalidDrawableCount
        case displayLinkOwner
    }
    public struct Assessment: Equatable, Sendable {
        public let disposition: PacingExperimentDisposition
        public let reason: Reason
    }

    public var optedIn: Bool
    public var displayCase: PacingDisplayCase
    public var presentationOwner: PresentationOwner
    /// The measurement engine must require every prescribed repetition and full
    /// eligible window, including complete transition observations. No prefix pass.
    public var measurementsComplete: Bool
    /// Real display measurements using API presentation reports; this does not
    /// claim physical scanout, capture-clock provenance, or input-to-photon evidence.
    public var measuredOnTargetDisplay: Bool
    /// Build must come from the complete comparison: existing modes fail and a
    /// prototype meets score, coverage and latency in every prescribed run.
    public var measuredDisposition: PacingExperimentDisposition
    public var sourceProvenance: PacingSourceProvenance
    /// Steady-rate eligibility is independent of the timestamp's provenance.
    public var steadySourceEligible: Bool
    public var cadenceReference: PacingCadenceReference
    public var fullscreen: Bool
    public var minimumRefreshIntervalSeconds: Double?
    public var maximumRefreshIntervalSeconds: Double?
    public var updateGranularitySeconds: Double?
    public var maximumDrawableCount: Int

    public init(optedIn: Bool = false, displayCase: PacingDisplayCase = .unclassified,
                presentationOwner: PresentationOwner = .standaloneImmediate,
                measurementsComplete: Bool = false, measuredOnTargetDisplay: Bool = false,
                measuredDisposition: PacingExperimentDisposition = .defer,
                sourceProvenance: PacingSourceProvenance = .unavailable, steadySourceEligible: Bool = false,
                cadenceReference: PacingCadenceReference = .init(), fullscreen: Bool = false,
                minimumRefreshIntervalSeconds: Double? = nil, maximumRefreshIntervalSeconds: Double? = nil,
                updateGranularitySeconds: Double? = nil, maximumDrawableCount: Int = 3) {
        self.optedIn = optedIn; self.displayCase = displayCase; self.presentationOwner = presentationOwner
        self.measurementsComplete = measurementsComplete; self.measuredOnTargetDisplay = measuredOnTargetDisplay
        self.measuredDisposition = measuredDisposition; self.sourceProvenance = sourceProvenance
        self.steadySourceEligible = steadySourceEligible; self.cadenceReference = cadenceReference
        self.fullscreen = fullscreen; self.minimumRefreshIntervalSeconds = minimumRefreshIntervalSeconds
        self.maximumRefreshIntervalSeconds = maximumRefreshIntervalSeconds
        self.updateGranularitySeconds = updateGranularitySeconds; self.maximumDrawableCount = maximumDrawableCount
    }

    public func assess(fittedPeriodSeconds period: Double) -> Assessment {
        func deferFor(_ reason: Reason) -> Assessment { Assessment(disposition: .defer, reason: reason) }
        guard optedIn else { return deferFor(.notOptedIn) }
        // A timed plan is never authorized for a layer owned by CAMetalDisplayLink.
        guard presentationOwner == .standaloneImmediate else { return deferFor(.displayLinkOwner) }
        guard measurementsComplete else { return deferFor(.measurementsIncomplete) }
        guard measuredOnTargetDisplay else { return deferFor(.targetDisplayUnmeasured) }
        guard sourceProvenance == .hostRTP else { return deferFor(.sourceUnavailable) }
        guard steadySourceEligible else { return deferFor(.sourceIneligible) }
        guard cadenceReference.kind != .unavailable, cadenceReference.feasible else { return deferFor(.referenceUnavailable) }
        guard displayCase == .externalAdaptiveSyncMac else { return deferFor(.unsupportedDisplayCase) }
        guard fullscreen else { return deferFor(.requiresFullscreen) }
        guard let minimum = minimumRefreshIntervalSeconds, let maximum = maximumRefreshIntervalSeconds,
              let granularity = updateGranularitySeconds, minimum.isFinite, maximum.isFinite,
              granularity.isFinite, minimum > 0, maximum >= minimum, granularity >= 0,
              period.isFinite, period > 0 else { return deferFor(.invalidDisplayTraits) }
        guard minimum < maximum, granularity == 0, cadenceReference.kind == .continuous else {
            return deferFor(.requiresContinuousVariableDisplay)
        }
        guard period >= minimum, period <= maximum else { return deferFor(.sourceOutOfRange) }
        guard maximumDrawableCount >= 2 else { return deferFor(.invalidDrawableCount) }
        switch measuredDisposition {
        case .drop: return Assessment(disposition: .drop, reason: .existingModeSufficient)
        case .defer: return deferFor(.measuredDecisionDeferred)
        case .build: return Assessment(disposition: .build, reason: .eligible)
        }
    }
}

/// Deterministic allowance and playout calculations only. This type owns no
/// drawable, queue, timer, clock, frame, or renderer. A plan cannot reserve a
/// drawable, cancel a scheduled present, or guarantee progress within its horizon.
/// It is not integrated into either existing pacing mode or any saved setting.
public struct ExperimentalPacingPolicy: Sendable {
    public enum InvalidInput: Error, Equatable, Sendable {
        case configuration, fittedPeriod, clock, clockWentBackwards, presentation, playoutTime, epochExhausted
    }
    public struct Configuration: Equatable, Sendable {
        public let holdSeconds: Double
        public let releaseSecondsPerSecond: Double
        public let rememberedRateCapacity: Int
        /// Provisional values from the design's transition example, not measured
        /// tuning or Nonary parity. Each replay can supply different finite values.
        public init(holdSeconds: Double = 8, releaseSecondsPerSecond: Double = 0.00025,
                    rememberedRateCapacity: Int = 8) throws {
            guard holdSeconds.isFinite, holdSeconds >= 0,
                  releaseSecondsPerSecond.isFinite, releaseSecondsPerSecond > 0,
                  (1...64).contains(rememberedRateCapacity) else { throw InvalidInput.configuration }
            self.holdSeconds = holdSeconds; self.releaseSecondsPerSecond = releaseSecondsPerSecond
            self.rememberedRateCapacity = rememberedRateCapacity
        }
    }
    /// The adapter retires these identities before teardown/reconfiguration. Any
    /// change clears learned allowance, hold, and remembered rates. Display/HDR
    /// changes must not reuse the previous identity even on the same screen.
    public struct Context: Equatable, Sendable {
        public let generation: UInt64
        public let displayEpoch: UInt64
        public let hdrEpoch: UInt64
        public let discontinuityEpoch: UInt64
        public init(generation: UInt64, displayEpoch: UInt64, hdrEpoch: UInt64, discontinuityEpoch: UInt64) {
            self.generation = generation; self.displayEpoch = displayEpoch
            self.hdrEpoch = hdrEpoch; self.discontinuityEpoch = discontinuityEpoch
        }
    }
    public enum Visit: String, Sendable { case cold, warm }
    public enum Change: String, Sendable {
        case none, reset, coldRate, rateTransition, capClamp, rememberedRestoration
        case attributableLateness, linearRelease
    }
    public enum PresentationEvidence: Equatable, Sendable {
        /// Both timestamps must refer to this same frame and calibrated host
        /// clock. Attribution and exactly-once reports are supplied by the join
        /// owner. GPU completion and estimated link targets are not presentations.
        case apiReported(targetSeconds: Double, presentedSeconds: Double, attributable: Bool)
        case explicitZero, censored, unavailable
    }
    public enum ObservationStatus: String, Sendable {
        case used, onTime, unattributed, explicitZero, censored, unavailable, staleContext, staleRate, inactive
    }
    public struct State: Equatable, Sendable {
        public let context: Context?
        public let rateID: UInt64?
        /// Capture this token with each planned frame/report. Every successful
        /// begin retires the previous token, even when returning to the same rate.
        public let rateEpoch: UInt64?
        public let visit: Visit?
        public let allowanceSeconds: Double
        /// Nominal scheduled-time horizon, not drawable pool availability.
        public let capSeconds: Double
        public let rememberedRateCount: Int
        public let assessment: ExperimentalPacingEligibility.Assessment
    }
    public struct Step: Equatable, Sendable {
        public let state: State
        public let change: Change
        public let observation: ObservationStatus?
    }
    public enum PlanStatus: String, Sendable { case ready, staleContext, staleRate, inactive }
    public struct Plan: Equatable, Sendable {
        public let state: State
        public let status: PlanStatus
        /// Nil unless all eligibility gates passed for a standalone owner.
        public let targetSeconds: Double?
        /// True means the source target was already too late for the render
        /// estimate, so playout targets now + that estimate rather than a queue.
        public let lateFrame: Bool?
    }
    private struct RememberedRate: Sendable {
        let id: UInt64
        let demandSeconds: Double
    }
    private let configuration: Configuration
    private var context: Context?
    private var rateID: UInt64?
    private var rateEpoch: UInt64?
    private var issuedRateEpochs: UInt64 = 0
    private var visit: Visit?
    private var allowance: Double = 0
    private var cap: Double = 0
    private var lastTime: Double?
    private var holdUntil: Double?
    private var remembered: [RememberedRate] = []
    private var assessment = ExperimentalPacingEligibility.Assessment(disposition: .defer, reason: .awaitingEvidence)

    public init(configuration: Configuration) { self.configuration = configuration }
    public var state: State {
        State(context: context, rateID: rateID, rateEpoch: rateEpoch, visit: visit, allowanceSeconds: allowance,
              capSeconds: cap, rememberedRateCount: remembered.count, assessment: assessment)
    }

    /// The caller supplies a stable rate ID from its epoch classifier; this core
    /// never infers capture provenance or a rate epoch from nominal FPS. On a warm
    /// return, remembered demand can only lower the carried allowance. New upward
    /// demand always requires fresh attributable presentation lateness.
    @discardableResult public mutating func beginRateEpoch(context nextContext: Context, rateID nextRate: UInt64,
            fittedPeriodSeconds period: Double, eligibility: ExperimentalPacingEligibility, at now: Double) throws -> Step {
        guard period.isFinite, period > 0, (period * 2).isFinite else { throw InvalidInput.fittedPeriod }
        try validateClock(now, comparingPrevious: context == nextContext)
        guard (now + configuration.holdSeconds).isFinite else { throw InvalidInput.clock }
        let nextAssessment = eligibility.assess(fittedPeriodSeconds: period)
        if nextAssessment.disposition == .build, context == nextContext, issuedRateEpochs == .max {
            throw InvalidInput.epochExhausted
        }
        var change: Change = .none
        if context != nextContext {
            clear(); context = nextContext; lastTime = now; change = .reset
        } else {
            change = release(at: now)
        }
        let wasActive = assessment.disposition == .build
        assessment = nextAssessment
        guard nextAssessment.disposition == .build else {
            allowance = 0; cap = 0; rateID = nil; rateEpoch = nil; visit = nil; holdUntil = nil; remembered.removeAll()
            return step(.reset)
        }
        issuedRateEpochs += 1; rateEpoch = issuedRateEpochs
        let nextCap = Double(min(2, eligibility.maximumDrawableCount - 1)) * period
        if wasActive, rateID == nextRate {
            if allowance > nextCap { allowance = nextCap; change = .capClamp }
            cap = nextCap
            return step(change)
        }
        let previousRate = rateID
        let saved = remembered.first { $0.id == nextRate }
        if wasActive, let previousRate { remember(previousRate, demand: allowance) }
        let carried = min(allowance, nextCap)
        allowance = min(carried, saved?.demandSeconds ?? carried)
        cap = nextCap; rateID = nextRate; visit = saved == nil ? .cold : .warm
        if allowance < carried { change = .rememberedRestoration }
        else if previousRate == nil { change = .coldRate }
        else { change = .rateTransition }
        return step(change)
    }

    /// Clears all learned state. No previously scheduled presentation is cancelled
    /// by this value operation; generation-safe native teardown remains required.
    @discardableResult public mutating func reset(context nextContext: Context, at now: Double) throws -> Step {
        try validateClock(now, comparingPrevious: false)
        let retainedEpochs = context == nextContext ? issuedRateEpochs : 0
        clear(); context = nextContext; lastTime = now
        issuedRateEpochs = retainedEpochs
        return step(.reset)
    }

    /// Time is supplied explicitly. Release is linear only after the last
    /// attributable lateness hold, and is floored at zero without sleeping.
    @discardableResult public mutating func advance(to now: Double) throws -> Step {
        try validateClock(now)
        // Finish mutation before capturing self for the value snapshot. Nesting
        // release inside step's argument can capture the pre-release receiver.
        let change = release(at: now)
        return step(change)
    }

    @discardableResult public mutating func observe(_ evidence: PresentationEvidence,
            context callbackContext: Context, rateEpoch callbackRateEpoch: UInt64?, at now: Double) throws -> Step {
        guard callbackContext == context else { return step(.none, observation: .staleContext) }
        if assessment.disposition == .build, callbackRateEpoch != rateEpoch { return step(.none, observation: .staleRate) }
        try validateClock(now)
        if case .apiReported(let target, let presented, _) = evidence {
            guard target.isFinite, target >= 0, presented.isFinite, presented > 0, presented <= now else {
                throw InvalidInput.presentation
            }
        }
        guard (now + configuration.holdSeconds).isFinite else { throw InvalidInput.clock }
        let released = release(at: now)
        guard assessment.disposition == .build else { return step(released, observation: .inactive) }
        switch evidence {
        case .apiReported(let target, let presented, let attributable):
            guard attributable else { return step(released, observation: .unattributed) }
            let lateness = presented - target
            guard lateness > 0 else { return step(released, observation: .onTime) }
            let previous = allowance
            // Saturating additive growth is a provisional, replayable rule. The
            // cap and fresh attribution constrain it; it is not a progress promise.
            allowance += min(lateness, cap - allowance)
            holdUntil = now + configuration.holdSeconds
            return step(allowance > previous ? .attributableLateness : released, observation: .used)
        case .explicitZero: return step(released, observation: .explicitZero)
        case .censored: return step(released, observation: .censored)
        case .unavailable: return step(released, observation: .unavailable)
        }
    }

    /// Pure proposal for a future standalone owner: max(mapped RTP + D, now +
    /// render estimate). The RTP mapping is not a synchronized capture clock.
    /// Existing drawable waits/timeouts, GPU admission and leases stay with the
    /// integration owner. No timed plan is produced for CAMetalDisplayLink.
    public mutating func plan(mappedSourceTimeSeconds mapped: Double, renderEstimateSeconds estimate: Double,
            context callbackContext: Context, rateEpoch callbackRateEpoch: UInt64?, at now: Double) throws -> Plan {
        guard callbackContext == context else {
            return Plan(state: state, status: .staleContext, targetSeconds: nil, lateFrame: nil)
        }
        if assessment.disposition == .build, callbackRateEpoch != rateEpoch {
            return Plan(state: state, status: .staleRate, targetSeconds: nil, lateFrame: nil)
        }
        try validateClock(now)
        guard mapped.isFinite, mapped >= 0, estimate.isFinite, estimate >= 0,
              (mapped + cap).isFinite, (now + estimate).isFinite else { throw InvalidInput.playoutTime }
        _ = release(at: now)
        guard assessment.disposition == .build else {
            return Plan(state: state, status: .inactive, targetSeconds: nil, lateFrame: nil)
        }
        let sourceTarget = mapped + allowance, ready = now + estimate
        return Plan(state: state, status: .ready, targetSeconds: max(sourceTarget, ready), lateFrame: sourceTarget < ready)
    }

    private func validateClock(_ now: Double, comparingPrevious: Bool = true) throws {
        guard now.isFinite, now >= 0 else { throw InvalidInput.clock }
        if comparingPrevious, let lastTime, now < lastTime { throw InvalidInput.clockWentBackwards }
    }
    private mutating func release(at now: Double) -> Change {
        defer { lastTime = now }
        guard assessment.disposition == .build, allowance > 0, let lastTime, let holdUntil else { return .none }
        let start = max(lastTime, holdUntil)
        guard now > start else { return .none }
        let previous = allowance
        allowance -= min(allowance, (now - start) * configuration.releaseSecondsPerSecond)
        return allowance < previous ? .linearRelease : .none
    }
    private mutating func remember(_ id: UInt64, demand: Double) {
        remembered.removeAll { $0.id == id }
        if remembered.count == configuration.rememberedRateCapacity { remembered.removeFirst() }
        remembered.append(RememberedRate(id: id, demandSeconds: demand))
    }
    private mutating func clear() {
        rateID = nil; rateEpoch = nil; issuedRateEpochs = 0
        visit = nil; allowance = 0; cap = 0; lastTime = nil; holdUntil = nil
        remembered.removeAll()
        assessment = ExperimentalPacingEligibility.Assessment(disposition: .defer, reason: .awaitingEvidence)
    }
    private func step(_ change: Change, observation: ObservationStatus? = nil) -> Step {
        Step(state: state, change: change, observation: observation)
    }
}
