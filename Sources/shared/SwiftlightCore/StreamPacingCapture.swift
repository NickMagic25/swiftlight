import Foundation

/// These cases are selected explicitly for a trial, never inferred from a model name.
public enum PacingDisplayCase: String, Codable, CaseIterable, Sendable {
    case externalAdaptiveSyncMac, macBookProMotion, iPadPro, iPhoneProMotion, unclassified
}
public enum PacingExperimentDisposition: String, Codable, Sendable { case build, `defer`, drop }
public enum PacingMeasurementMode: String, Codable, Sendable { case immediate, displayLink, experimentalSourcePaced }
public enum PacingReferenceKind: String, Codable, Sendable { case unavailable, continuous, quantized, intentionallyRetimed }
public enum PacingSourceProvenance: String, Codable, Sendable { case unavailable, hostRTP, receiveSynthesized }
public enum PacingRunKind: String, Codable, Sendable { case steady, transition, variableSource }
public enum PacingEvidenceKind: String, Codable, Sendable { case deterministicReplay, liveAPIReported }

public struct PacingCadenceReference: Codable, Equatable, Sendable {
    public var kind: PacingReferenceKind
    public var slotSeconds: Double?
    public var inferred: Bool
    /// Declared before mode comparison. An observed regular sequence alone cannot establish feasibility.
    public var feasible: Bool
    public init(kind: PacingReferenceKind = .unavailable, slotSeconds: Double? = nil,
                inferred: Bool = false, feasible: Bool = false) {
        self.kind = kind; self.slotSeconds = slotSeconds; self.inferred = inferred; self.feasible = feasible
    }
}

public struct PacingDisplayTraits: Codable, Equatable, Sendable {
    public var minimumRefreshInterval: Double?
    public var maximumRefreshInterval: Double?
    public var updateGranularity: Double?
    public var maximumFramesPerSecond: Int?
    public var maximumDrawableCount: Int
    public var fullScreen: Bool?
    public init(minimumRefreshInterval: Double? = nil, maximumRefreshInterval: Double? = nil,
                updateGranularity: Double? = nil, maximumFramesPerSecond: Int? = nil,
                maximumDrawableCount: Int = 3, fullScreen: Bool? = nil) {
        self.minimumRefreshInterval = minimumRefreshInterval; self.maximumRefreshInterval = maximumRefreshInterval
        self.updateGranularity = updateGranularity; self.maximumFramesPerSecond = maximumFramesPerSecond
        self.maximumDrawableCount = maximumDrawableCount; self.fullScreen = fullScreen
    }
}

/// Each store has a separate declared finite bound. Hitting any bound stops the entire capture.
public struct PacingCaptureBudgets: Codable, Equatable, Sendable {
    static let maximumFrameRecords = 262_144
    static let maximumPendingJoins = 262_144
    static let maximumDedupKeys = 262_144
    static let maximumPresentationAttempts = 524_288
    static let maximumMetadataEntries = 65_536
    static let maximumAggregateBins = 65_537
    static let maximumDuration = 3_600.0

    /// Explicit opt-in collection budget. This changes storage capacity, not
    /// cadence scoring, required windows, clock provenance or presentation policy.
    public static let benchmark240V1 = PacingCaptureBudgets(
        frameRecords: 262_144, pendingJoins: 262_144, dedupKeys: 262_144,
        presentationAttempts: 524_288, metadataEntries: 65_536,
        aggregateBins: 901, maximumDurationSeconds: 900)
    public var frameRecords: Int
    public var pendingJoins: Int
    public var dedupKeys: Int
    public var presentationAttempts: Int
    public var metadataEntries: Int
    public var aggregateBins: Int
    public var maximumDurationSeconds: Double
    public init(frameRecords: Int = 65_536, pendingJoins: Int = 65_536, dedupKeys: Int = 65_536,
                presentationAttempts: Int = 65_536, metadataEntries: Int = 65_536,
                aggregateBins: Int = 65_537, maximumDurationSeconds: Double = 1_200) {
        self.frameRecords = min(Self.maximumFrameRecords, max(1, frameRecords))
        self.pendingJoins = min(Self.maximumPendingJoins, max(1, pendingJoins))
        self.dedupKeys = min(Self.maximumDedupKeys, max(1, dedupKeys))
        self.presentationAttempts = min(Self.maximumPresentationAttempts, max(1, presentationAttempts))
        self.metadataEntries = min(Self.maximumMetadataEntries, max(1, metadataEntries))
        self.aggregateBins = min(Self.maximumAggregateBins, max(1, aggregateBins))
        self.maximumDurationSeconds = maximumDurationSeconds.isFinite && maximumDurationSeconds > 0 ? min(Self.maximumDuration, maximumDurationSeconds) : 1_200
    }
}

public struct PacingCapturePlan: Codable, Sendable {
    public var displayCase: PacingDisplayCase
    public var mode: PacingMeasurementMode
    public var reference: PacingCadenceReference
    public var kind: PacingRunKind
    public var evidenceKind: PacingEvidenceKind
    public var repetition: Int
    public var warmupSeconds: Double
    public var requiredEligibleSeconds: Double
    public var joinTimeoutSeconds: Double
    public var budgets: PacingCaptureBudgets
    public init(displayCase: PacingDisplayCase = .unclassified, mode: PacingMeasurementMode = .immediate,
                reference: PacingCadenceReference = .init(), kind: PacingRunKind = .steady,
                evidenceKind: PacingEvidenceKind = .deterministicReplay, repetition: Int = 1,
                warmupSeconds: Double = 120, requiredEligibleSeconds: Double? = nil,
                joinTimeoutSeconds: Double = 2, budgets: PacingCaptureBudgets = .init()) {
        self.displayCase = displayCase; self.mode = mode; self.reference = reference; self.kind = kind
        self.evidenceKind = evidenceKind; self.repetition = repetition
        self.warmupSeconds = warmupSeconds.isFinite ? max(0, warmupSeconds) : 120
        let required = requiredEligibleSeconds ?? (kind == .transition ? 120 : 300)
        self.requiredEligibleSeconds = required.isFinite && required > 0 ? required : 300
        self.joinTimeoutSeconds = joinTimeoutSeconds.isFinite && joinTimeoutSeconds > 0 ? min(2, joinTimeoutSeconds) : 2
        self.budgets = budgets
    }
}

public struct PacingFrameIdentity: Codable, Hashable, Sendable {
    public let sessionEpoch: UInt64
    public let generation: UInt64
    public let hostFrameID: UInt64
    public init(sessionEpoch: UInt64, generation: UInt64, hostFrameID: UInt64) {
        self.sessionEpoch = sessionEpoch; self.generation = generation; self.hostFrameID = hostFrameID
    }
}
/// A capture-local slot, carried in immutable submission metadata through inline/out-of-order callbacks.
/// It is not a native pointer and is never reused. Native generation is bound from actual decoder evidence.
public struct PacingFrameToken: Hashable, Sendable {
    public let index: Int
    public let epoch: UInt64
    public init(index: Int, epoch: UInt64) { self.index = index; self.epoch = epoch }
}
public struct PacingAttemptToken: Hashable, Sendable {
    public let index: Int
    public init(index: Int) { self.index = index }
}
public enum PacingTerminalOutcome: String, Codable, CaseIterable, Sendable {
    case presented, missingBeforeDecode, decodeRejected, decodeFailed, noDisplay
    case mailboxReplaced, selectionReplaced, gpuCapacity, renderFailure, stale, cancelled
    case explicitZeroPresentation, censored, unknown
}

public struct PacingFrameRecord: Codable, Sendable {
    public var sessionEpoch: UInt64
    public var hostFrameID: UInt64
    public var generation: UInt64?
    public var rtpTimestamp: UInt32?
    public var provenance: PacingSourceProvenance
    /// These optional stage values are all in the decoder's local monotonic domain.
    public var observedSeconds: Double
    public var firstPacketSeconds: Double?
    public var enqueueSeconds: Double?
    public var admissionSeconds: Double?
    public var decodeCompleteSeconds: Double?
    public var admitted = false
    public var decoded = false
    public var terminal: PacingTerminalOutcome?
    public var firstPositiveAttempt: Int?
    public var repeatPresentations: UInt64 = 0
    public var zeroPresentationReports: UInt64 = 0
    public var intendedScheduleSeconds: Double?
    public var scheduledAllowanceSeconds: Double?
    public var identity: PacingFrameIdentity? {
        generation.map { .init(sessionEpoch: sessionEpoch, generation: $0, hostFrameID: hostFrameID) }
    }
    public init(sessionEpoch: UInt64, hostFrameID: UInt64, generation: UInt64? = nil,
                rtpTimestamp: UInt32? = nil, provenance: PacingSourceProvenance = .unavailable,
                observedSeconds: Double, firstPacketSeconds: Double? = nil, enqueueSeconds: Double? = nil) {
        self.sessionEpoch = sessionEpoch; self.hostFrameID = hostFrameID; self.generation = generation
        self.rtpTimestamp = rtpTimestamp; self.provenance = provenance; self.observedSeconds = observedSeconds
        self.firstPacketSeconds = firstPacketSeconds; self.enqueueSeconds = enqueueSeconds
    }
}

public struct PacingPresentationRecord: Codable, Sendable {
    public var frameIndex: Int
    public var renderSubmissionID: UInt64
    public var drawableID: UInt64?
    /// Raw presentation stays in Core Animation host time, separately from calibrated local stages.
    public var presentedSeconds: Double?
    public var presentedLocalSeconds: Double?
    public var calibrationUncertaintySeconds: Double?
    public var selectedLocalSeconds: Double?
    public var commitLocalSeconds: Double?
    public var gpuCompleteLocalSeconds: Double?
    public var presentationCallbackLocalSeconds: Double?
    public var explicitZero = false
    public var gpuFailed = false
    public init(frameIndex: Int, renderSubmissionID: UInt64, drawableID: UInt64? = nil,
                selectedLocalSeconds: Double? = nil, commitLocalSeconds: Double? = nil) {
        self.frameIndex = frameIndex; self.renderSubmissionID = renderSubmissionID; self.drawableID = drawableID
        self.selectedLocalSeconds = selectedLocalSeconds; self.commitLocalSeconds = commitLocalSeconds
    }
}

public enum PacingExclusionReason: String, Codable, Sendable { case warmup, settling, generation, displayChange, hdrChange, phaseChange }
public struct PacingExclusion: Codable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let reason: PacingExclusionReason
    public init(startSeconds: Double, endSeconds: Double, reason: PacingExclusionReason) {
        self.startSeconds = startSeconds; self.endSeconds = endSeconds; self.reason = reason
    }
}
public enum PacingRuntimeEventKind: String, Codable, Sendable { case display, power, thermal, phase, generation, hdr }
public struct PacingRuntimeEvent: Codable, Equatable, Sendable {
    public var seconds: Double
    public var kind: PacingRuntimeEventKind
    public var display: PacingDisplayTraits?
    public var lowPowerMode: Bool?
    public var thermalState: Int?
    public var mode: PacingMeasurementMode?
    public init(seconds: Double, kind: PacingRuntimeEventKind, display: PacingDisplayTraits? = nil,
                lowPowerMode: Bool? = nil, thermalState: Int? = nil, mode: PacingMeasurementMode? = nil) {
        self.seconds = seconds; self.kind = kind; self.display = display
        self.lowPowerMode = lowPowerMode; self.thermalState = thermalState
        self.mode = mode
    }
}
public struct PacingAggregateBin: Codable, Sendable {
    public var second: Int
    public var observedFrames: UInt32
}
public enum PacingCaptureStopReason: String, Codable, Sendable {
    case frameCapacity, pendingCapacity, dedupCapacity, attemptCapacity, metadataCapacity, aggregateCapacity
    case durationCapacity, invalidClock, identityConflict, configurationChange
}
public struct PacingCaptureSnapshot: Codable, Sendable {
    public let schemaVersion = 1
    public var plan: PacingCapturePlan
    public var startSeconds: Double?
    public var endSeconds: Double?
    public var finished = false
    public var stopReason: PacingCaptureStopReason?
    public var truncatedAfterSeconds: Double?
    public var frames: [PacingFrameRecord] = []
    public var presentations: [PacingPresentationRecord] = []
    public var runtime: [PacingRuntimeEvent] = []
    public var exclusions: [PacingExclusion] = []
    public var aggregates: [PacingAggregateBin] = []
    public var latePresentationReports: UInt64 = 0
    public let sourceClock = "host RTP 90kHz; capture-clock provenance unavailable"
    public let localClock = "decoder monotonic; presentation is Core Animation host time with optional measured calibration"
    public let presentationScope = "API-reported drawable presentation; not physical scanout or photons"
    public var frameRecordStride: Int { MemoryLayout<PacingFrameRecord>.stride }
    public var presentationRecordStride: Int { MemoryLayout<PacingPresentationRecord>.stride }
    public init(plan: PacingCapturePlan) { self.plan = plan }
}

/// Deterministic bounded reducer. No timers, native owners, UI, callbacks or wall clock reads.
/// A stopped prefix is immutable. Snapshot analysis is descriptive until completeness is established.
public struct PacingCaptureState: Sendable {
    private struct SourceKey: Hashable, Sendable { let epoch: UInt64; let id: UInt64 }
    private var snapshot: PacingCaptureSnapshot
    private var dedup: [SourceKey: Int] = [:]
    private var bins: [Int: Int] = [:]
    // A subset of retained frame indices, bounded by frameRecords. This private
    // marker avoids scanning attempts and adds no field to schema-1 frame records.
    private var submittedFrames: Set<Int> = []
    private var epoch: UInt64 = 0
    private var pending = 0
    private var expirationCursor = 0
    public init(plan: PacingCapturePlan = .init()) {
        // Public Codable inputs can bypass member initializers. Normalize every finite
        // storage bound again at the reducer boundary before allocating or indexing.
        let b = plan.budgets
        let budgets = PacingCaptureBudgets(frameRecords: b.frameRecords, pendingJoins: b.pendingJoins,
            dedupKeys: b.dedupKeys, presentationAttempts: b.presentationAttempts,
            metadataEntries: b.metadataEntries, aggregateBins: b.aggregateBins,
            maximumDurationSeconds: b.maximumDurationSeconds)
        snapshot = .init(plan: .init(displayCase: plan.displayCase, mode: plan.mode, reference: plan.reference,
            kind: plan.kind, evidenceKind: plan.evidenceKind, repetition: plan.repetition,
            warmupSeconds: plan.warmupSeconds, requiredEligibleSeconds: plan.requiredEligibleSeconds,
            joinTimeoutSeconds: plan.joinTimeoutSeconds, budgets: budgets))
        if budgets == .benchmark240V1 {
            // Reserve only for the explicitly larger profile. Ordinary capture
            // keeps its existing allocation behavior; no resident-memory or
            // collection-overhead claim follows from these finite reservations.
            snapshot.frames.reserveCapacity(budgets.frameRecords)
            snapshot.presentations.reserveCapacity(budgets.presentationAttempts)
            snapshot.aggregates.reserveCapacity(budgets.aggregateBins)
            dedup.reserveCapacity(budgets.dedupKeys)
            submittedFrames.reserveCapacity(budgets.frameRecords)
            bins.reserveCapacity(budgets.aggregateBins)
        }
    }
    private var writable: Bool { !snapshot.finished && snapshot.stopReason == nil }
    private mutating func stop(_ reason: PacingCaptureStopReason, at seconds: Double) {
        guard snapshot.stopReason == nil else { return }
        let boundedTime = seconds.isFinite && seconds >= 0 ? seconds : snapshot.frames.last?.observedSeconds ?? snapshot.startSeconds ?? 0
        snapshot.stopReason = reason; snapshot.endSeconds = boundedTime
        snapshot.truncatedAfterSeconds = snapshot.startSeconds.map { max(0, boundedTime - $0) }
    }
    public mutating func beginEpoch(at seconds: Double) {
        guard writable else { return }
        guard epoch < UInt64.max else { stop(.identityConflict, at: seconds); return }
        epoch += 1
        runtime(.init(seconds: seconds, kind: .generation))
    }
    public mutating func configureMode(_ mode: PacingMeasurementMode, at seconds: Double) {
        guard writable else { return }
        if snapshot.plan.mode != mode && !snapshot.presentations.isEmpty { stop(.configurationChange, at: seconds); return }
        snapshot.plan.mode = mode
        runtime(.init(seconds: seconds, kind: .phase, mode: mode))
    }
    public mutating func observeSource(hostFrameID: UInt64, rtpTimestamp: UInt32?, at seconds: Double,
                                      firstPacketSeconds: Double? = nil, enqueueSeconds: Double? = nil,
                                      provenance: PacingSourceProvenance = .hostRTP) -> PacingFrameToken? {
        guard writable else { return nil }
        guard seconds.isFinite, seconds >= 0,
              snapshot.frames.last.map({ seconds >= $0.observedSeconds }) ?? true else { stop(.invalidClock, at: seconds); return nil }
        advance(to: seconds)
        guard writable else { return nil }
        let key = SourceKey(epoch: epoch, id: hostFrameID)
        if let index = dedup[key] {
            guard snapshot.frames[index].rtpTimestamp == rtpTimestamp else { stop(.identityConflict, at: seconds); return nil }
            return .init(index: index, epoch: epoch)
        }
        let limits = snapshot.plan.budgets
        if snapshot.frames.count == limits.frameRecords { stop(.frameCapacity, at: seconds); return nil }
        if dedup.count == limits.dedupKeys { stop(.dedupCapacity, at: seconds); return nil }
        if pending == limits.pendingJoins { stop(.pendingCapacity, at: seconds); return nil }
        let start = snapshot.startSeconds ?? seconds
        if seconds - start >= limits.maximumDurationSeconds { stop(.durationCapacity, at: seconds); return nil }
        let second = Int(floor(seconds - start))
        if bins[second] == nil && snapshot.aggregates.count == limits.aggregateBins { stop(.aggregateCapacity, at: seconds); return nil }
        snapshot.startSeconds = start
        let index = snapshot.frames.count
        snapshot.frames.append(.init(sessionEpoch: epoch, hostFrameID: hostFrameID, rtpTimestamp: rtpTimestamp,
            provenance: rtpTimestamp == nil ? .unavailable : provenance, observedSeconds: seconds,
            firstPacketSeconds: valid(firstPacketSeconds), enqueueSeconds: valid(enqueueSeconds)))
        dedup[key] = index; pending += 1
        if let bin = bins[second] { snapshot.aggregates[bin].observedFrames += 1 }
        else { bins[second] = snapshot.aggregates.count; snapshot.aggregates.append(.init(second: second, observedFrames: 1)) }
        return .init(index: index, epoch: epoch)
    }
    private func valid(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
    private func index(_ token: PacingFrameToken) -> Int? {
        guard snapshot.frames.indices.contains(token.index), snapshot.frames[token.index].sessionEpoch == token.epoch else { return nil }
        return token.index
    }
    public mutating func bindGeneration(_ token: PacingFrameToken, generation: UInt64) {
        guard writable, let i = index(token) else { return }
        if let prior = snapshot.frames[i].generation, prior != generation { stop(.identityConflict, at: snapshot.frames[i].observedSeconds); return }
        snapshot.frames[i].generation = generation
    }
    public mutating func admitted(_ token: PacingFrameToken, at seconds: Double?) {
        guard writable, let i = index(token) else { return }
        snapshot.frames[i].admitted = true
        if let seconds = valid(seconds) { snapshot.frames[i].admissionSeconds = seconds }
    }
    public mutating func decoded(_ token: PacingFrameToken, generation: UInt64, at seconds: Double?) {
        bindGeneration(token, generation: generation)
        guard writable, let i = index(token) else { return }
        snapshot.frames[i].decoded = true; snapshot.frames[i].decodeCompleteSeconds = valid(seconds)
    }
    public mutating func terminate(_ token: PacingFrameToken, reason: PacingTerminalOutcome) {
        guard writable, let i = index(token), reason != .presented else { return }
        if snapshot.frames[i].terminal == nil { snapshot.frames[i].terminal = reason; pending -= 1 }
    }
    /// The surface displaced this exact decoded selection before rendering it.
    /// A prior submission may still report presentation, so selection replacement
    /// must never resolve a frame that has any render attempt or terminal evidence.
    public mutating func discardBeforeRender(_ token: PacingFrameToken, generation: UInt64) {
        guard writable, let i = index(token), snapshot.frames[i].generation == generation,
              snapshot.frames[i].terminal == nil, !submittedFrames.contains(i) else { return }
        terminate(token, reason: .selectionReplaced)
    }
    /// Future standalone retiming owners record their actual intended CA-host-time
    /// schedule separately from source RTP. Existing modes leave both fields unavailable.
    public mutating func intendedSchedule(_ token: PacingFrameToken, at seconds: Double, allowanceSeconds: Double?) {
        guard writable, let i = index(token), seconds.isFinite, seconds > 0 else { return }
        snapshot.frames[i].intendedScheduleSeconds = seconds
        snapshot.frames[i].scheduledAllowanceSeconds = allowanceSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
    public mutating func submitted(_ token: PacingFrameToken, renderSubmissionID: UInt64, drawableID: UInt64?,
                                   selectedLocalSeconds: Double?, commitLocalSeconds: Double?) -> PacingAttemptToken? {
        guard writable, let i = index(token) else { return nil }
        guard snapshot.presentations.count < snapshot.plan.budgets.presentationAttempts else {
            stop(.attemptCapacity, at: snapshot.frames[i].observedSeconds); return nil
        }
        let attempt = snapshot.presentations.count
        submittedFrames.insert(i)
        snapshot.presentations.append(.init(frameIndex: i, renderSubmissionID: renderSubmissionID, drawableID: drawableID,
            selectedLocalSeconds: valid(selectedLocalSeconds), commitLocalSeconds: valid(commitLocalSeconds)))
        return .init(index: attempt)
    }
    public mutating func committed(_ token: PacingAttemptToken, at seconds: Double?) {
        guard writable, snapshot.presentations.indices.contains(token.index) else { return }
        snapshot.presentations[token.index].commitLocalSeconds = valid(seconds)
    }
    public mutating func gpuCompleted(_ token: PacingAttemptToken, at seconds: Double?, succeeded: Bool) {
        if let seconds = valid(seconds) { advance(to: seconds) }
        guard writable, snapshot.presentations.indices.contains(token.index) else { return }
        snapshot.presentations[token.index].gpuCompleteLocalSeconds = valid(seconds)
        snapshot.presentations[token.index].gpuFailed = !succeeded
        if !succeeded {
            let i = snapshot.presentations[token.index].frameIndex
            terminate(.init(index: i, epoch: snapshot.frames[i].sessionEpoch), reason: .renderFailure)
        }
    }
    public mutating func presented(_ token: PacingAttemptToken, at seconds: Double, localSeconds: Double?,
                                   calibrationUncertaintySeconds: Double?, callbackLocalSeconds: Double?) {
        if let callback = valid(callbackLocalSeconds) { advance(to: callback) }
        guard writable, snapshot.presentations.indices.contains(token.index) else { return }
        let a = token.index, i = snapshot.presentations[a].frameIndex
        guard snapshot.presentations[a].presentedSeconds == nil, !snapshot.presentations[a].explicitZero else { return }
        snapshot.presentations[a].presentationCallbackLocalSeconds = valid(callbackLocalSeconds)
        if expirationCursor > i && snapshot.frames[i].terminal != .presented {
            snapshot.latePresentationReports += 1; return
        }
        if seconds == 0 {
            snapshot.presentations[a].explicitZero = true; snapshot.frames[i].zeroPresentationReports += 1
            terminate(.init(index: i, epoch: snapshot.frames[i].sessionEpoch), reason: .explicitZeroPresentation)
        } else if seconds.isFinite, seconds > 0 {
            snapshot.presentations[a].presentedSeconds = seconds
            if let uncertainty = calibrationUncertaintySeconds, uncertainty.isFinite, uncertainty >= 0, uncertainty <= 0.001 {
                snapshot.presentations[a].presentedLocalSeconds = valid(localSeconds)
                snapshot.presentations[a].calibrationUncertaintySeconds = uncertainty
            }
            if snapshot.frames[i].firstPositiveAttempt == nil {
                if snapshot.frames[i].terminal == nil { pending -= 1 }
                snapshot.frames[i].firstPositiveAttempt = a; snapshot.frames[i].terminal = .presented
            } else { snapshot.frames[i].repeatPresentations += 1 }
        }
    }
    public mutating func runtime(_ event: PacingRuntimeEvent) {
        advance(to: event.seconds)
        guard writable else { return }
        guard event.seconds.isFinite, event.seconds >= 0 else { stop(.invalidClock, at: event.seconds); return }
        if let previous = snapshot.runtime.last, previous.kind == event.kind,
           previous.display == event.display, previous.lowPowerMode == event.lowPowerMode,
           previous.thermalState == event.thermalState, previous.mode == event.mode { return }
        guard snapshot.runtime.count + snapshot.exclusions.count < snapshot.plan.budgets.metadataEntries else { stop(.metadataCapacity, at: event.seconds); return }
        snapshot.runtime.append(event)
    }
    public mutating func exclude(_ interval: PacingExclusion) {
        advance(to: interval.startSeconds)
        guard writable else { return }
        guard interval.startSeconds.isFinite, interval.endSeconds.isFinite, interval.endSeconds >= interval.startSeconds else { stop(.invalidClock, at: interval.startSeconds); return }
        guard snapshot.runtime.count + snapshot.exclusions.count < snapshot.plan.budgets.metadataEntries else { stop(.metadataCapacity, at: interval.startSeconds); return }
        snapshot.exclusions.append(interval)
    }
    public mutating func advance(to seconds: Double) {
        guard writable else { return }
        guard seconds.isFinite, seconds >= 0 else { stop(.invalidClock, at: seconds); return }
        let deadline = snapshot.startSeconds.map { $0 + snapshot.plan.budgets.maximumDurationSeconds }
        let effective = deadline.map { min(seconds, $0) } ?? seconds
        while expirationCursor < snapshot.frames.count,
              effective - snapshot.frames[expirationCursor].observedSeconds >= snapshot.plan.joinTimeoutSeconds {
            if snapshot.frames[expirationCursor].terminal == nil { snapshot.frames[expirationCursor].terminal = .censored; pending -= 1 }
            expirationCursor += 1
        }
        if let deadline, seconds >= deadline { stop(.durationCapacity, at: deadline) }
    }
    public mutating func capture(at seconds: Double, finish: Bool = false) -> PacingCaptureSnapshot {
        advance(to: seconds)
        if writable {
            snapshot.endSeconds = seconds
            if finish {
                for i in snapshot.frames.indices where snapshot.frames[i].terminal == nil { snapshot.frames[i].terminal = .unknown }
                pending = 0; snapshot.finished = true
            }
        }
        return snapshot
    }
}

/// The only synchronized owner. It stores bounded scalar values and never invokes
/// callers, decoder controls or native APIs under its lock. Off by default in apps.
public final class PacingCaptureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var state: PacingCaptureState
    public init(plan: PacingCapturePlan) { state = .init(plan: plan) }
    public func beginEpoch(at seconds: Double) { lock.lock(); defer { lock.unlock() }; state.beginEpoch(at: seconds) }
    public func configureMode(_ mode: PacingMeasurementMode, at seconds: Double) { lock.lock(); defer { lock.unlock() }; state.configureMode(mode, at: seconds) }
    public func observeSource(hostFrameID: UInt64, rtpTimestamp: UInt32?, at seconds: Double,
                              firstPacketSeconds: Double? = nil, enqueueSeconds: Double? = nil) -> PacingFrameToken? {
        lock.lock(); defer { lock.unlock() }
        return state.observeSource(hostFrameID: hostFrameID, rtpTimestamp: rtpTimestamp, at: seconds,
            firstPacketSeconds: firstPacketSeconds, enqueueSeconds: enqueueSeconds)
    }
    public func bindGeneration(_ token: PacingFrameToken, generation: UInt64) { lock.lock(); defer { lock.unlock() }; state.bindGeneration(token, generation: generation) }
    public func admitted(_ token: PacingFrameToken, at seconds: Double?) { lock.lock(); defer { lock.unlock() }; state.admitted(token, at: seconds) }
    public func decoded(_ token: PacingFrameToken, generation: UInt64, at seconds: Double?) { lock.lock(); defer { lock.unlock() }; state.decoded(token, generation: generation, at: seconds) }
    public func terminate(_ token: PacingFrameToken, reason: PacingTerminalOutcome) { lock.lock(); defer { lock.unlock() }; state.terminate(token, reason: reason) }
    public func discardBeforeRender(_ token: PacingFrameToken, generation: UInt64) { lock.lock(); defer { lock.unlock() }; state.discardBeforeRender(token, generation: generation) }
    public func intendedSchedule(_ token: PacingFrameToken, at seconds: Double, allowanceSeconds: Double?) { lock.lock(); defer { lock.unlock() }; state.intendedSchedule(token, at: seconds, allowanceSeconds: allowanceSeconds) }
    public func submitted(_ token: PacingFrameToken, renderSubmissionID: UInt64, drawableID: UInt64?, selectedLocalSeconds: Double?, commitLocalSeconds: Double?) -> PacingAttemptToken? {
        lock.lock(); defer { lock.unlock() }; return state.submitted(token, renderSubmissionID: renderSubmissionID, drawableID: drawableID, selectedLocalSeconds: selectedLocalSeconds, commitLocalSeconds: commitLocalSeconds)
    }
    public func committed(_ token: PacingAttemptToken, at seconds: Double?) { lock.lock(); defer { lock.unlock() }; state.committed(token, at: seconds) }
    public func gpuCompleted(_ token: PacingAttemptToken, at seconds: Double?, succeeded: Bool) { lock.lock(); defer { lock.unlock() }; state.gpuCompleted(token, at: seconds, succeeded: succeeded) }
    public func presented(_ token: PacingAttemptToken, at seconds: Double, localSeconds: Double?, calibrationUncertaintySeconds: Double?, callbackLocalSeconds: Double?) {
        lock.lock(); defer { lock.unlock() }; state.presented(token, at: seconds, localSeconds: localSeconds, calibrationUncertaintySeconds: calibrationUncertaintySeconds, callbackLocalSeconds: callbackLocalSeconds)
    }
    public func runtime(_ event: PacingRuntimeEvent) { lock.lock(); defer { lock.unlock() }; state.runtime(event) }
    public func exclude(_ interval: PacingExclusion) { lock.lock(); defer { lock.unlock() }; state.exclude(interval) }
    public func capture(at seconds: Double, finish: Bool = false) -> PacingCaptureSnapshot { lock.lock(); defer { lock.unlock() }; return state.capture(at: seconds, finish: finish) }
}
