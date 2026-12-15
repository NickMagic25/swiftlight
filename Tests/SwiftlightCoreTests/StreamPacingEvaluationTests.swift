import Foundation
import Testing
@testable import SwiftlightCore

struct StreamPacingEvaluationTests {
    private func fixture(fps: Double = 60, seconds: Double = 4,
                         mode: PacingMeasurementMode = .immediate, repetition: Int = 1,
                         evidence: PacingEvidenceKind = .deterministicReplay,
                         required: Double = 2, latency: Double = 0.05,
                         jitter: Double = 0, slot: Double? = nil) -> PacingCaptureSnapshot {
        let reference = PacingCadenceReference(kind: slot == nil ? .continuous : .quantized,
            slotSeconds: slot, inferred: false, feasible: true)
        let plan = PacingCapturePlan(displayCase: .externalAdaptiveSyncMac, mode: mode,
            reference: reference, evidenceKind: evidence, repetition: repetition,
            warmupSeconds: 0, requiredEligibleSeconds: required)
        var snapshot = PacingCaptureSnapshot(plan: plan)
        snapshot.startSeconds = 10; snapshot.finished = true
        let count = Int((seconds * fps).rounded()) + 1
        for index in 0..<count {
            let elapsed = Double(index) / fps, observed = 10 + elapsed
            var frame = PacingFrameRecord(sessionEpoch: 1, hostFrameID: UInt64(index), generation: 7,
                rtpTimestamp: UInt32((elapsed * 90_000).rounded()), provenance: .hostRTP,
                observedSeconds: observed, firstPacketSeconds: observed, enqueueSeconds: observed + 0.0001)
            frame.admitted = true; frame.decoded = true
            frame.admissionSeconds = observed + 0.0002; frame.decodeCompleteSeconds = observed + 0.001
            frame.terminal = .presented; frame.firstPositiveAttempt = index
            var attempt = PacingPresentationRecord(frameIndex: index, renderSubmissionID: UInt64(index),
                drawableID: UInt64(index), selectedLocalSeconds: observed + 0.002, commitLocalSeconds: observed + 0.003)
            let sourcePresentation = slot.map { (elapsed / $0).rounded() * $0 } ?? elapsed
            let offset = index.isMultiple(of: 2) ? jitter : -jitter
            attempt.presentedSeconds = 1_000 + 10 + sourcePresentation + latency + offset
            attempt.presentedLocalSeconds = 10 + sourcePresentation + latency + offset
            attempt.calibrationUncertaintySeconds = 0.00001
            attempt.gpuCompleteLocalSeconds = observed + 0.004
            snapshot.frames.append(frame); snapshot.presentations.append(attempt)
        }
        snapshot.endSeconds = 10 + Double(count) / fps
        snapshot.runtime = [.init(seconds: 10, kind: .display, display: .init(
            minimumRefreshInterval: 1 / 120, maximumRefreshInterval: 1,
            updateGranularity: slot ?? 0, maximumFramesPerSecond: 120, fullScreen: true)),
            .init(seconds: 10, kind: .power, lowPowerMode: false),
            .init(seconds: 10, kind: .thermal, thermalState: 0)]
        return snapshot
    }

    private func transitionFixture(_ phases: [(rate: Double, seconds: Double)]) -> PacingCaptureSnapshot {
        let count = phases.reduce(0) { $0 + Int(($1.rate * $1.seconds).rounded()) }
        var snapshot = fixture(fps: 2, seconds: Double(count - 1) / 2, required: 120)
        snapshot.plan.kind = .transition
        var elapsed = 0.0, index = 0
        for phase in phases {
            for _ in 0..<Int((phase.rate * phase.seconds).rounded()) {
                let observed = 10 + elapsed
                snapshot.frames[index].observedSeconds = observed
                snapshot.frames[index].rtpTimestamp = UInt32((elapsed * 90_000).rounded())
                snapshot.frames[index].firstPacketSeconds = observed
                snapshot.frames[index].enqueueSeconds = observed + 0.0001
                snapshot.frames[index].admissionSeconds = observed + 0.0002
                snapshot.frames[index].decodeCompleteSeconds = observed + 0.001
                snapshot.presentations[index].selectedLocalSeconds = observed + 0.002
                snapshot.presentations[index].commitLocalSeconds = observed + 0.003
                snapshot.presentations[index].gpuCompleteLocalSeconds = observed + 0.004
                snapshot.presentations[index].presentedSeconds = 1_000 + observed + 0.05
                snapshot.presentations[index].presentedLocalSeconds = observed + 0.05
                elapsed += 1 / phase.rate; index += 1
            }
        }
        snapshot.endSeconds = 10 + elapsed
        return snapshot
    }

    @Test func rtpWrapAndDiscontinuitiesHaveExplicitMeaning() {
        var unwrap = PacingRTPUnwrapper()
        let first = unwrap.observe(0xffff_fff0), wrapped = unwrap.observe(0x20)
        #expect(!first.discontinuity)
        #expect(wrapped.unwrappedTicks - first.unwrappedTicks == 48)
        #expect(!wrapped.discontinuity)
        #expect(unwrap.observe(0x20).discontinuity)
        #expect(unwrap.observe(0x10).discontinuity)
        #expect(unwrap.observe(0x8000_0010).discontinuity)
    }

    @Test func stageTotalsAreNotTerminalTotals() {
        let result = PacingRunEvaluation.evaluate(fixture(fps: 25, seconds: 3.96))
        #expect(result.accounting.intendedFrames == 100)
        #expect(result.accounting.admittedFrames == 100)
        #expect(result.accounting.decodedFrames == 100)
        #expect(result.accounting.terminals[.presented] == 100)
        #expect(result.accounting.terminalFrames == result.accounting.intendedFrames)
        #expect(result.accounting.coverage == 1)
    }

    @Test func halfDeliveryCannotPassByLookingLikeSmoothLowerFPS() throws {
        var snapshot = fixture(fps: 120)
        for index in snapshot.frames.indices where !index.isMultiple(of: 2) {
            snapshot.frames[index].terminal = .mailboxReplaced
            snapshot.frames[index].firstPositiveAttempt = nil
        }
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect((try #require(result.scoredAccounting.coverage)) < 0.51)
        #expect((try #require(result.cadenceScore)) < 0.01)
        #expect(!result.passesCadence)
    }

    @Test func explicitZeroAndCensoredRemainExclusiveAndDistinct() {
        var snapshot = fixture(fps: 2)
        snapshot.frames[3].terminal = .explicitZeroPresentation
        snapshot.frames[3].firstPositiveAttempt = nil
        snapshot.frames[3].zeroPresentationReports = 1
        snapshot.frames[4].terminal = .censored; snapshot.frames[4].firstPositiveAttempt = nil
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.accounting.terminals[.explicitZeroPresentation] == 1)
        #expect(result.accounting.terminals[.censored] == 1)
        #expect(result.accounting.zeroPresentationReports == 1)
        #expect(result.accounting.terminalFrames == 9)
        #expect(result.accounting.intendedFrames == 9)
    }

    @Test func gapsAndHostIDWrapDoNotInventFramesOrGenerations() {
        var snapshot = fixture(fps: 2, seconds: 1.5)
        let identifiers: [UInt64] = [UInt64.max - 1, UInt64.max, 0, 2]
        for index in snapshot.frames.indices { snapshot.frames[index].hostFrameID = identifiers[index] }
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.accounting.spans.count == 2)
        #expect(result.accounting.intendedFrames == 5)
        #expect(result.accounting.terminals[.missingBeforeDecode] == 1)
        #expect(result.accounting.terminalFrames == 5)
        snapshot.frames[2].generation = nil
        let unknown = PacingRunEvaluation.evaluate(snapshot)
        #expect(unknown.accounting.spans.contains { $0.generation == nil })
    }

    @Test func sameHostIDsInDifferentGenerationsAreDifferentFrames() {
        var snapshot = fixture(fps: 2, seconds: 1.5)
        for index in 2..<4 {
            snapshot.frames[index].generation = 8
            snapshot.frames[index].hostFrameID = UInt64(index - 2)
        }
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.accounting.intendedFrames == 4)
        #expect(result.accounting.spans.count == 2)
        #expect(!result.reasons.contains(.duplicateIdentity))
    }

    @Test func repeatReportsDoNotIncreaseDeliveryCoverage() {
        var snapshot = fixture(fps: 2)
        snapshot.frames[4].repeatPresentations = 99
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.accounting.repeatPresentations == 99)
        #expect(result.accounting.intendedFrames == 9)
        #expect(result.accounting.terminals[.presented] == 9)
        #expect(result.accounting.coverage == 1)
    }

    @Test func regularSynthesizedTimestampsCannotAcquireSourceProvenance() {
        var snapshot = fixture()
        for index in snapshot.frames.indices { snapshot.frames[index].provenance = .receiveSynthesized }
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.cadenceScore == nil)
        #expect(!result.complete)
        #expect(result.reasons.contains(.unavailableSource))
        // Local same-frame latency remains usable independently of RTP provenance.
        #expect(!result.latency.firstPacketToPresentation.samples.isEmpty)
    }

    @Test func unboundNativeGenerationKeepsDenominatorButCannotPassIdentityClaims() {
        var snapshot = fixture()
        for index in snapshot.frames.indices { snapshot.frames[index].generation = nil }
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.accounting.intendedFrames == UInt64(snapshot.frames.count))
        #expect(result.reasons.contains(.unknownGeneration))
        #expect(!result.complete)
    }

    @Test func overlappingExclusionsAreAUnion() throws {
        var snapshot = fixture(fps: 10, seconds: 10)
        snapshot.plan.warmupSeconds = 2
        snapshot.exclusions = [.init(startSeconds: 11, endSeconds: 14, reason: .hdrChange),
                               .init(startSeconds: 13, endSeconds: 15, reason: .displayChange)]
        let result = PacingRunEvaluation.evaluate(snapshot)
        // [10,12] warmup, [10,11] settling, [11,14] HDR, [13,15] screen -> [10,15].
        #expect(abs(result.eligibleSeconds - 5.1) < 1e-8)
        #expect((try #require(result.cadenceScore)) > 0.999)
    }

    @Test func quantizationFollowsASequenceRatherThanRoundingEachInterval() throws {
        let result = PacingRunEvaluation.evaluate(fixture(fps: 90, slot: 1 / 120))
        #expect((try #require(result.cadenceScore)) > 0.999)
        #expect(result.passesCadence)
        var continuous = fixture(fps: 90, slot: 1 / 120)
        continuous.plan.reference = .init(kind: .continuous, feasible: true)
        continuous.runtime[0].display?.updateGranularity = 0
        let raw = PacingRunEvaluation.evaluate(continuous)
        #expect((try #require(raw.cadenceScore)) < 0.9)
    }

    @Test func mobileSlotInferenceNeverBecomesKnownContinuousGranularity() {
        var snapshot = fixture(fps: 90, slot: 1 / 120)
        snapshot.plan.displayCase = .iPadPro
        snapshot.runtime[0].display?.minimumRefreshInterval = nil
        snapshot.runtime[0].display?.maximumRefreshInterval = nil
        snapshot.runtime[0].display?.updateGranularity = nil
        #expect(!PacingRunEvaluation.evaluate(snapshot).passesCadence)
        snapshot.plan.reference.inferred = true
        let inferred = PacingRunEvaluation.evaluate(snapshot)
        #expect(inferred.passesCadence)
        #expect((inferred.rawSourceCadenceScore ?? 1) < 0.9)
        #expect((inferred.cadenceScore ?? 0) > 0.999)
        #expect(!inferred.physicalAcceptanceEstablished)
        snapshot.plan.reference = .init(kind: .continuous, feasible: true)
        #expect(!PacingRunEvaluation.evaluate(snapshot).passesCadence)
    }

    @Test func deliberateRetimingRecordsItsDeviationRatherThanClaimingSourceFidelity() throws {
        var snapshot = fixture(mode: .experimentalSourcePaced)
        snapshot.plan.reference = .init(kind: .intentionallyRetimed, feasible: true)
        for index in snapshot.frames.indices {
            let intended = Double(index) * 0.018
            snapshot.frames[index].intendedScheduleSeconds = intended
            snapshot.presentations[index].presentedSeconds = 1_010.05 + intended
            snapshot.presentations[index].presentedLocalSeconds = 10.05 + intended
        }
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect((try #require(result.cadenceScore)) > 0.999)
        #expect((result.epochs.first?.intendedVersusSourceDeviationSeconds.last ?? 0) > 0.3)
        snapshot.frames[120].intendedScheduleSeconds = nil
        #expect(!PacingRunEvaluation.evaluate(snapshot).complete)
    }

    @Test func outOfRangeIsDescriptiveAndDoesNotPassAsInRangeSmoothness() {
        var snapshot = fixture(fps: 60)
        snapshot.runtime[0].display?.minimumRefreshInterval = 1 / 50
        snapshot.runtime[0].display?.maximumFramesPerSecond = 50
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.reasons.contains(.outOfRange))
        #expect(result.epochs.allSatisfy { $0.outOfRange })
        #expect(result.scoredAccounting.intendedFrames == 0)
        #expect(!result.passesCadence)
    }

    @Test func latencyRequiresTheSameAttemptAndValidCalibration() throws {
        var snapshot = fixture(fps: 2)
        snapshot.presentations[3].calibrationUncertaintySeconds = 0.002
        snapshot.presentations[4].presentedLocalSeconds = nil
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.latency.firstPacketToPresentation.missingSamples == 2)
        #expect(abs((try #require(result.latency.firstPacketToPresentation.medianSeconds)) - 0.05) < 1e-8)
        snapshot.frames[5].firstPositiveAttempt = 0 // Another frame's attempt cannot satisfy this frame.
        let crossed = PacingRunEvaluation.evaluate(snapshot)
        #expect(crossed.reasons.contains(.invalidPresentationAttempt))
        #expect(crossed.accounting.terminals[.unknown] == 1)
    }

    @Test func truncationAndShortReplayCannotBecomeOperationalPassingRuns() {
        var snapshot = fixture()
        let descriptive = PacingRunEvaluation.evaluate(snapshot)
        #expect(descriptive.complete)
        #expect(descriptive.passesCadence)
        #expect(!descriptive.prescribedWindowComplete)
        snapshot.stopReason = .metadataCapacity; snapshot.truncatedAfterSeconds = 4
        let truncated = PacingRunEvaluation.evaluate(snapshot)
        #expect(!truncated.complete)
        #expect(truncated.reasons.contains(.truncatedCapture))
        snapshot.stopReason = nil; snapshot.truncatedAfterSeconds = nil
        snapshot.plan.evidenceKind = .liveAPIReported
        let live = PacingRunEvaluation.evaluate(snapshot)
        #expect(!live.complete)
        #expect(live.reasons.contains(.insufficientEligibleWindow))
    }

    @Test func decodedOrMutatedSnapshotsMustHonorEveryDeclaredFiniteStoreBound() {
        var snapshot = fixture()
        snapshot.plan.budgets.frameRecords = 2
        let overDeclaredLimit = PacingRunEvaluation.evaluate(snapshot)
        #expect(overDeclaredLimit.reasons.contains(.invalidPlan))
        #expect(overDeclaredLimit.reasons.contains(.truncatedCapture))
        #expect(overDeclaredLimit.epochs.isEmpty)
        snapshot.plan.budgets.frameRecords = PacingCaptureBudgets.maximumFrameRecords + 1
        #expect(PacingRunEvaluation.evaluate(snapshot).reasons.contains(.invalidPlan))
        snapshot.plan.budgets.frameRecords = 65_536
        snapshot.plan.budgets.metadataEntries = 1
        #expect(PacingRunEvaluation.evaluate(snapshot).epochs.isEmpty)
        snapshot.plan.budgets.metadataEntries = 65_536
        snapshot.runtime[0].display?.maximumRefreshInterval = .infinity
        let malformedTrait = PacingRunEvaluation.evaluate(snapshot)
        #expect(malformedTrait.reasons.contains(.unavailableReference))
        #expect(!malformedTrait.prescribedWindowComplete)
    }

    @Test func enlargedBenchmarkLimitsDoNotRelaxOtherStoresOrDeclaredBounds() {
        let fields: [(WritableKeyPath<PacingCaptureBudgets, Int>, Int)] = [
            (\.frameRecords, PacingCaptureBudgets.maximumFrameRecords),
            (\.pendingJoins, PacingCaptureBudgets.maximumPendingJoins),
            (\.dedupKeys, PacingCaptureBudgets.maximumDedupKeys),
            (\.presentationAttempts, PacingCaptureBudgets.maximumPresentationAttempts),
            (\.metadataEntries, PacingCaptureBudgets.maximumMetadataEntries),
            (\.aggregateBins, PacingCaptureBudgets.maximumAggregateBins)
        ]
        for (field, maximum) in fields {
            var snapshot = fixture()
            snapshot.plan.budgets = .benchmark240V1
            snapshot.plan.budgets[keyPath: field] = maximum + 1
            let invalid = PacingRunEvaluation.evaluate(snapshot)
            #expect(invalid.reasons.contains(.invalidPlan))
            #expect(invalid.epochs.isEmpty)
        }
        var snapshot = fixture()
        snapshot.plan.budgets = .benchmark240V1
        snapshot.plan.budgets.presentationAttempts = 2
        #expect(PacingRunEvaluation.evaluate(snapshot).reasons.contains(.invalidPlan))
        snapshot.plan.budgets = .benchmark240V1
        snapshot.plan.budgets.metadataEntries = 2
        #expect(PacingRunEvaluation.evaluate(snapshot).reasons.contains(.invalidPlan))
        snapshot.plan.budgets = .benchmark240V1
        snapshot.plan.budgets.metadataEntries = 3
        snapshot.exclusions = [.init(startSeconds: 10, endSeconds: 11, reason: .hdrChange)]
        #expect(PacingRunEvaluation.evaluate(snapshot).reasons.contains(.invalidPlan))
        snapshot.exclusions = []
        snapshot.plan.budgets = .benchmark240V1
        snapshot.plan.budgets.dedupKeys = 2
        #expect(PacingRunEvaluation.evaluate(snapshot).reasons.contains(.invalidPlan))
        snapshot.plan.budgets = .benchmark240V1
        snapshot.plan.budgets.aggregateBins = 1
        snapshot.aggregates = [.init(second: 0, observedFrames: 1), .init(second: 1, observedFrames: 1)]
        #expect(PacingRunEvaluation.evaluate(snapshot).reasons.contains(.invalidPlan))
        snapshot.aggregates = []
        snapshot.plan.budgets = .benchmark240V1
        snapshot.plan.budgets.pendingJoins = 1
        snapshot.frames[0].terminal = nil; snapshot.frames[1].terminal = nil
        #expect(PacingRunEvaluation.evaluate(snapshot).reasons.contains(.invalidPlan))
    }

    @Test func oneCensoredFrameWithoutNativeGenerationDoesNotCreateAZeroCensorRule() {
        var snapshot = fixture(fps: 10, seconds: 302, required: 300)
        snapshot.frames[1_505].generation = nil
        snapshot.frames[1_505].decoded = false
        snapshot.frames[1_505].decodeCompleteSeconds = nil
        snapshot.frames[1_505].terminal = .censored
        snapshot.frames[1_505].firstPositiveAttempt = nil
        let result = PacingRunEvaluation.evaluate(snapshot)
        #expect(result.accounting.intendedFrames == UInt64(snapshot.frames.count))
        #expect(result.accounting.terminalFrames == result.accounting.intendedFrames)
        #expect(result.accounting.terminals[.missingBeforeDecode, default: 0] == 0)
        #expect(result.accounting.terminals[.censored] == 1)
        #expect(result.epochs.count == 1)
        #expect(!result.reasons.contains(.unknownGeneration))
        #expect(result.prescribedWindowComplete)
        #expect(result.passesCadence)
    }

    @Test func confirmedRateEpochsNeedCompleteRecoveryAndEligibleWindows() {
        let complete = PacingRunEvaluation.evaluate(transitionFixture([(2, 125), (4, 125), (2, 125)]))
        #expect(complete.epochs.count == 3)
        #expect(complete.epochs.allSatisfy { $0.recoverySeconds != nil })
        #expect(complete.prescribedWindowComplete)
        let settlingLeavesTooLittle = PacingRunEvaluation.evaluate(transitionFixture([(2, 125), (4, 120), (2, 125)]))
        #expect(!settlingLeavesTooLittle.prescribedWindowComplete)
        #expect(settlingLeavesTooLittle.reasons.contains(.incompleteTransition))
        let briefExcursion = PacingRunEvaluation.evaluate(transitionFixture([(2, 5), (4, 0.5), (2, 5)]))
        #expect(briefExcursion.epochs.count == 1)
    }

    @Test func threeCompleteRunsAndExplicitMatchingAreRequired() {
        let runs = (1...3).map { repetition in
            PacingRunEvaluation.evaluate(fixture(fps: 2, seconds: 302, repetition: repetition, required: 300))
        }
        #expect(runs.allSatisfy { $0.prescribedWindowComplete })
        #expect(PacingExperimentEvaluation.compare(runs).disposition == .defer)
        let drop = PacingExperimentEvaluation.compare(runs, matchedConditionsVerified: true)
        #expect(drop.disposition == .drop)
        #expect(!drop.physicalAcceptanceEstablished)
        #expect(PacingExperimentEvaluation.compare(Array(runs.prefix(2)), matchedConditionsVerified: true).disposition == .defer)
    }

    @Test func eachRecordedDisplayFieldMustMatchBeforeAnExistingModeCanDropTheExperiment() {
        let changes: [(inout PacingDisplayTraits) -> Void] = [
            { $0.minimumRefreshInterval = 1 / 144 },
            { $0.maximumRefreshInterval = 0.75 },
            { $0.maximumFramesPerSecond = 144 },
            { $0.maximumDrawableCount = 2 }
        ]
        for change in changes {
            var runs: [PacingRunEvaluation] = []
            for repetition in 1...3 {
                var snapshot = fixture(fps: 2, seconds: 302, repetition: repetition,
                    evidence: .liveAPIReported, required: 300)
                if repetition == 2 {
                    var traits = snapshot.runtime[0].display!
                    change(&traits); snapshot.runtime[0].display = traits
                }
                runs.append(.evaluate(snapshot))
            }
            #expect(runs.allSatisfy { $0.prescribedWindowComplete && $0.passesCadence })
            let result = PacingExperimentEvaluation.compare(runs, matchedConditionsVerified: true)
            #expect(result.disposition == .defer)
            #expect(result.reasons.contains(.displayCohortMismatch))
            #expect(result.reasons.contains(.unmatchedConditions))
        }
        var quantized: [PacingRunEvaluation] = []
        for repetition in 1...3 {
            var snapshot = fixture(fps: 2, seconds: 302, repetition: repetition,
                evidence: .liveAPIReported, required: 300, slot: 1 / 120)
            if repetition == 2 { snapshot.runtime[0].display?.updateGranularity = 1 / 60 }
            quantized.append(.evaluate(snapshot))
        }
        #expect(quantized.allSatisfy { $0.prescribedWindowComplete && $0.passesCadence })
        #expect(PacingExperimentEvaluation.compare(quantized, matchedConditionsVerified: true).disposition == .defer)
    }

    @Test func unknownDisplayFieldsStayUnknownAndCannotBridgeTwoContradictoryKnownCohorts() {
        var snapshots = (1...3).map { repetition in
            var snapshot = fixture(fps: 2, seconds: 302, repetition: repetition,
                evidence: .liveAPIReported, required: 300, slot: 1 / 120)
            snapshot.plan.displayCase = .iPadPro
            snapshot.plan.reference.inferred = true
            return snapshot
        }
        snapshots[1].runtime[0].display?.minimumRefreshInterval = nil
        snapshots[1].runtime[0].display?.maximumFramesPerSecond = nil
        let sameKnownValues = snapshots.map(PacingRunEvaluation.evaluate)
        #expect(sameKnownValues.allSatisfy { $0.prescribedWindowComplete && $0.passesCadence })
        #expect(sameKnownValues[1].displayCohorts.first?.traits?.minimumRefreshInterval == nil)
        #expect(sameKnownValues[1].displayCohorts.first?.traits?.maximumFramesPerSecond == nil)
        #expect(PacingExperimentEvaluation.compare(sameKnownValues, matchedConditionsVerified: true).disposition == .drop)
        snapshots[2].runtime[0].display?.minimumRefreshInterval = 1 / 144
        let contradicted = snapshots.map(PacingRunEvaluation.evaluate)
        #expect(contradicted.allSatisfy { $0.prescribedWindowComplete && $0.passesCadence })
        #expect(PacingExperimentEvaluation.compare(contradicted, matchedConditionsVerified: true).disposition == .defer)
        let unknownFirst = [contradicted[1], contradicted[0], contradicted[2]]
        #expect(PacingExperimentEvaluation.compare(unknownFirst, matchedConditionsVerified: true).disposition == .defer)
        for index in snapshots.indices {
            snapshots[index].runtime[0].display?.minimumRefreshInterval = nil
            snapshots[index].runtime[0].display?.maximumRefreshInterval = nil
        }
        snapshots[0].runtime[0].display?.minimumRefreshInterval = 1 / 30
        snapshots[2].runtime[0].display?.maximumRefreshInterval = 1 / 120
        let impossibleMergedRange = PacingExperimentEvaluation.compare(snapshots.map(PacingRunEvaluation.evaluate),
            matchedConditionsVerified: true)
        #expect(impossibleMergedRange.disposition == .defer)
        #expect(impossibleMergedRange.reasons.contains(.displayCohortMismatch))
    }

    @Test func aPrototypeUnderDifferentRecordedDrawableConditionsCannotBuild() {
        var runs: [PacingRunEvaluation] = []
        for mode in [PacingMeasurementMode.immediate, .displayLink, .experimentalSourcePaced] {
            for repetition in 1...3 {
                var snapshot = fixture(fps: 2, seconds: 302, mode: mode, repetition: repetition,
                    evidence: .liveAPIReported, required: 300, jitter: mode == .experimentalSourcePaced ? 0 : 0.02)
                if mode == .experimentalSourcePaced { snapshot.runtime[0].display?.maximumDrawableCount = 2 }
                runs.append(.evaluate(snapshot))
            }
        }
        #expect(runs.allSatisfy { $0.prescribedWindowComplete })
        let result = PacingExperimentEvaluation.compare(runs, matchedConditionsVerified: true)
        #expect(result.disposition == .defer)
        #expect(result.reasons.contains(.displayCohortMismatch))
    }

    @Test func completeWallWindowCannotRenormalizeMissingCadenceBoundaryEvidence() {
        let boundary = PacingRunEvaluation.evaluate(fixture(fps: 2, seconds: 300.5, required: 300))
        #expect(abs(boundary.eligibleSeconds - 300) < 1e-8)
        #expect(abs(boundary.evaluatedCadenceSeconds - 299.5) < 1e-8)
        #expect(!boundary.prescribedWindowComplete)
        #expect(!boundary.complete)
        let extended = PacingRunEvaluation.evaluate(fixture(fps: 2, seconds: 301, required: 300))
        #expect(extended.evaluatedCadenceSeconds >= 300 - 1e-8)
        #expect(extended.prescribedWindowComplete)
    }

    @Test func recordedPowerOrThermalContradictionOverridesExternalMatchingAttestation() {
        var snapshots = (1...3).map { fixture(fps: 2, seconds: 302, repetition: $0, required: 300) }
        snapshots[1].runtime.append(.init(seconds: 150, kind: .power, lowPowerMode: true))
        let lowPower = PacingExperimentEvaluation.compare(snapshots.map(PacingRunEvaluation.evaluate), matchedConditionsVerified: true)
        #expect(lowPower.disposition == .defer)
        #expect(lowPower.reasons.contains(.lowPowerModeEnabled))
        snapshots[1].runtime.removeLast()
        snapshots[1].runtime.append(.init(seconds: 150, kind: .thermal, thermalState: 1))
        let thermal = PacingExperimentEvaluation.compare(snapshots.map(PacingRunEvaluation.evaluate), matchedConditionsVerified: true)
        #expect(thermal.disposition == .defer)
        #expect(thermal.reasons.contains(.thermalNotNominal))
    }

    @Test func excludedSurfaceStartupMaySettleButScoredCohortChangesCannotHideBehindExclusions() {
        var startup = fixture(fps: 2, seconds: 306, required: 300)
        startup.plan.warmupSeconds = 4
        let ready = startup.runtime[0].display!
        var windowed = ready; windowed.fullScreen = false
        startup.runtime[0].display = nil // Renderer has not attached at the first RTP frame.
        startup.runtime[1].lowPowerMode = true
        startup.runtime[2].thermalState = 1
        startup.runtime.append(.init(seconds: 11.5, kind: .display, display: windowed))
        startup.runtime.append(.init(seconds: 13, kind: .display, display: ready))
        startup.runtime.append(.init(seconds: 13, kind: .power, lowPowerMode: false))
        startup.runtime.append(.init(seconds: 13, kind: .thermal, thermalState: 0))
        let settled = PacingRunEvaluation.evaluate(startup)
        #expect(settled.prescribedWindowComplete)
        #expect(settled.runtimeQualification.macKnownFullScreen == true)
        #expect(settled.epochs.first?.referenceQualifiedAtSeconds == 14)
        #expect(!settled.reasons.contains(.fullscreenRequired))
        #expect(startup.runtime.contains { $0.display?.fullScreen == false })
        let settledRuns = (1...3).map { repetition in
            var snapshot = startup; snapshot.plan.repetition = repetition
            return PacingRunEvaluation.evaluate(snapshot)
        }
        #expect(PacingExperimentEvaluation.compare(settledRuns, matchedConditionsVerified: true).disposition == .drop)

        var changed = startup
        changed.runtime.append(.init(seconds: 16, kind: .display, display: windowed))
        changed.runtime.append(.init(seconds: 16.5, kind: .display, display: ready))
        changed.exclusions.append(.init(startSeconds: 15, endSeconds: 17, reason: .displayChange))
        let differentCohort = PacingRunEvaluation.evaluate(changed)
        #expect(!differentCohort.prescribedWindowComplete)
        #expect(differentCohort.reasons.contains(.displayConditionsChanged))
        #expect(differentCohort.reasons.contains(.unavailableReference))

        changed = startup
        changed.runtime.append(.init(seconds: 16, kind: .power, lowPowerMode: true))
        let scoredPowerChange = PacingRunEvaluation.evaluate(changed)
        #expect(!scoredPowerChange.prescribedWindowComplete)
        #expect(scoredPowerChange.reasons.contains(.lowPowerModeEnabled))
    }

    @Test func gapSeverityIsWeightedByElapsedTimeNotFrameCount() throws {
        var snapshot = fixture(fps: 2, seconds: 302, required: 300)
        snapshot.frames[300].terminal = .cancelled
        snapshot.frames[300].firstPositiveAttempt = nil
        let result = PacingRunEvaluation.evaluate(snapshot)
        // The positive pair spanning one missing2fps frame lasts1s: 1/120 weighted loss.
        #expect(abs((try #require(result.cadenceScore)) - (1 - 1.0 / 120)) < 1e-8)
        #expect((try #require(result.scoredAccounting.coverage)) > 0.995)
        #expect(!result.passesCadence)
    }

    @Test func experimentalBuildNeedsBaselineFailureAndLatencyProtection() {
        var runs: [PacingRunEvaluation] = []
        for repetition in 1...3 {
            for mode in [PacingMeasurementMode.immediate, .displayLink] {
                runs.append(.evaluate(fixture(fps: 2, seconds: 302, mode: mode,
                    repetition: repetition, required: 300, jitter: 0.02)))
            }
            runs.append(.evaluate(fixture(fps: 2, seconds: 302, mode: .experimentalSourcePaced,
                repetition: repetition, required: 300, latency: 0.06)))
        }
        #expect(PacingExperimentEvaluation.compare(runs, matchedConditionsVerified: true).disposition == .build)
        let baselineOnly = runs.filter { $0.plan.mode != .experimentalSourcePaced }
        let slow = (1...3).map { repetition in
            PacingRunEvaluation.evaluate(fixture(fps: 2, seconds: 302, mode: .experimentalSourcePaced,
                repetition: repetition, required: 300, latency: 0.8))
        }
        let result = PacingExperimentEvaluation.compare(baselineOnly + slow, matchedConditionsVerified: true)
        #expect(result.disposition == .defer)
        #expect(result.reasons.contains(.latencyRegression))
    }
}
