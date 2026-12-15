import XCTest
@testable import SwiftlightCore

final class ExperimentalPacingPolicyTests: XCTestCase {
    private let context = ExperimentalPacingPolicy.Context(generation: 1, displayEpoch: 1, hdrEpoch: 1, discontinuityEpoch: 1)
    private func eligible(drawables: Int = 3) -> ExperimentalPacingEligibility {
        ExperimentalPacingEligibility(optedIn: true, displayCase: .externalAdaptiveSyncMac,
            measurementsComplete: true, measuredOnTargetDisplay: true, measuredDisposition: .build,
            sourceProvenance: .hostRTP, steadySourceEligible: true,
            cadenceReference: .init(kind: .continuous, feasible: true),
            fullscreen: true, minimumRefreshIntervalSeconds: 1.0 / 240,
            maximumRefreshIntervalSeconds: 1.0 / 30, updateGranularitySeconds: 0,
            maximumDrawableCount: drawables)
    }
    private func policy(hold: Double = 8, release: Double = 0.00025, memory: Int = 8,
                        period: Double = 0.01, eligibility: ExperimentalPacingEligibility? = nil) throws -> ExperimentalPacingPolicy {
        var result = ExperimentalPacingPolicy(configuration: try .init(holdSeconds: hold,
            releaseSecondsPerSecond: release, rememberedRateCapacity: memory))
        try result.beginRateEpoch(context: context, rateID: 1, fittedPeriodSeconds: period,
                                  eligibility: eligibility ?? eligible(), at: 0)
        return result
    }
    @discardableResult private func late(_ policy: inout ExperimentalPacingPolicy, seconds: Double,
                                        at now: Double) throws -> ExperimentalPacingPolicy.Step {
        try policy.observe(.apiReported(targetSeconds: now - seconds, presentedSeconds: now, attributable: true),
                           context: context, rateEpoch: policy.state.rateEpoch, at: now)
    }

    func testAbsentTargetDisplayEvidenceAndDefaultOptOutNeverPlanTimedPresentation() throws {
        var unselected = try policy(eligibility: ExperimentalPacingEligibility())
        XCTAssertEqual(unselected.state.assessment.disposition, .defer)
        XCTAssertEqual(unselected.state.assessment.reason, .notOptedIn)
        XCTAssertNil(try unselected.plan(mappedSourceTimeSeconds: 1, renderEstimateSeconds: 0,
                                         context: context, rateEpoch: unselected.state.rateEpoch, at: 1).targetSeconds)
        var missing = eligible(); missing.measuredOnTargetDisplay = false
        var experiment = try policy(eligibility: missing)
        XCTAssertEqual(experiment.state.assessment.reason, .targetDisplayUnmeasured)
        XCTAssertEqual(try late(&experiment, seconds: 0.1, at: 1).observation, .inactive)
        XCTAssertEqual(experiment.state.allowanceSeconds, 0)
        XCTAssertEqual(try experiment.plan(mappedSourceTimeSeconds: 2, renderEstimateSeconds: 0,
                                           context: context, rateEpoch: experiment.state.rateEpoch, at: 2).status, .inactive)
    }

    func testEligibilityGatesAreIndependentAndIncompletePrefixesCannotPass() {
        typealias Eligibility = ExperimentalPacingEligibility
        let mutations: [(Eligibility.Reason, (inout Eligibility) -> Void)] = [
            (.notOptedIn, { $0.optedIn = false }),
            (.measurementsIncomplete, { $0.measurementsComplete = false }),
            (.targetDisplayUnmeasured, { $0.measuredOnTargetDisplay = false }),
            (.measuredDecisionDeferred, { $0.measuredDisposition = .defer }),
            (.sourceUnavailable, { $0.sourceProvenance = .unavailable }),
            (.sourceUnavailable, { $0.sourceProvenance = .receiveSynthesized }),
            (.sourceIneligible, { $0.steadySourceEligible = false }),
            (.referenceUnavailable, { $0.cadenceReference.kind = .unavailable }),
            (.referenceUnavailable, { $0.cadenceReference.feasible = false }),
            (.requiresFullscreen, { $0.fullscreen = false }),
            (.invalidDisplayTraits, { $0.updateGranularitySeconds = nil }),
            (.invalidDisplayTraits, { $0.minimumRefreshIntervalSeconds = .nan }),
            (.invalidDisplayTraits, { $0.maximumRefreshIntervalSeconds = .infinity }),
            (.requiresContinuousVariableDisplay, { $0.minimumRefreshIntervalSeconds = 1.0 / 30 }),
            (.requiresContinuousVariableDisplay, { $0.updateGranularitySeconds = 1.0 / 120 }),
            (.requiresContinuousVariableDisplay, { $0.cadenceReference.kind = .quantized }),
            (.requiresContinuousVariableDisplay, { $0.cadenceReference.kind = .intentionallyRetimed }),
            (.invalidDrawableCount, { $0.maximumDrawableCount = 1 })
        ]
        XCTAssertEqual(eligible().assess(fittedPeriodSeconds: 0.01).disposition, .build)
        for (reason, mutate) in mutations {
            var input = eligible(); mutate(&input)
            let result = input.assess(fittedPeriodSeconds: 0.01)
            XCTAssertEqual(result.disposition, .defer, "\(reason)")
            XCTAssertEqual(result.reason, reason)
        }
        XCTAssertEqual(eligible().assess(fittedPeriodSeconds: 1.0 / 300).reason, .sourceOutOfRange)
        XCTAssertEqual(eligible().assess(fittedPeriodSeconds: 1.0 / 20).reason, .sourceOutOfRange)
    }

    func testMeasuredExistingModeSuccessProducesDropOnlyWithCompleteEvidence() {
        var input = eligible(); input.measuredDisposition = .drop
        XCTAssertEqual(input.assess(fittedPeriodSeconds: 0.01).disposition, .drop)
        input.measurementsComplete = false
        XCTAssertEqual(input.assess(fittedPeriodSeconds: 0.01).disposition, .defer)
    }

    func testAllOtherDisplayCasesStayDeferredAndLinkOwnerNeverGetsTimedPlan() throws {
        let otherDisplays: [PacingDisplayCase] = [.macBookProMotion, .iPadPro, .iPhoneProMotion, .unclassified]
        for display in otherDisplays {
            var input = eligible(); input.displayCase = display
            XCTAssertEqual(input.assess(fittedPeriodSeconds: 0.01).reason, .unsupportedDisplayCase)
        }
        var input = eligible(); input.presentationOwner = .cametalDisplayLink
        var experiment = try policy(eligibility: input)
        XCTAssertEqual(experiment.state.assessment.reason, .displayLinkOwner)
        let result = try experiment.plan(mappedSourceTimeSeconds: 1, renderEstimateSeconds: 0.001,
                                         context: context, rateEpoch: experiment.state.rateEpoch, at: 0.5)
        XCTAssertEqual(result.status, .inactive)
        XCTAssertNil(result.targetSeconds)
    }

    func testOnlyAttributablePositiveAPIReportedLatenessGrowsAllowance() throws {
        var experiment = try policy()
        let reports: [ExperimentalPacingPolicy.PresentationEvidence] = [
            .apiReported(targetSeconds: 1, presentedSeconds: 1, attributable: true),
            .apiReported(targetSeconds: 1.01, presentedSeconds: 1, attributable: true),
            .apiReported(targetSeconds: 1, presentedSeconds: 1.005, attributable: false),
            .explicitZero, .censored, .unavailable
        ]
        let statuses: [ExperimentalPacingPolicy.ObservationStatus] = [.onTime, .onTime, .unattributed, .explicitZero, .censored, .unavailable]
        for (index, report) in reports.enumerated() {
            let step = try experiment.observe(report, context: context, rateEpoch: experiment.state.rateEpoch, at: Double(index + 2))
            XCTAssertEqual(step.observation, statuses[index])
            XCTAssertEqual(step.state.allowanceSeconds, 0)
        }
        let learned = try late(&experiment, seconds: 0.004, at: 8)
        XCTAssertEqual(learned.change, .attributableLateness)
        XCTAssertEqual(learned.state.allowanceSeconds, 0.004, accuracy: 1e-12)
    }

    func testDrawableCountCapsGrowthAtOneOrTwoFittedPeriods() throws {
        for (count, expected) in [(2, 0.01), (3, 0.02), (4, 0.02)] {
            var experiment = try policy(eligibility: eligible(drawables: count))
            for now in [1.0, 2, 3] { try late(&experiment, seconds: 0.1, at: now) }
            XCTAssertEqual(experiment.state.capSeconds, expected, accuracy: 1e-12)
            XCTAssertEqual(experiment.state.allowanceSeconds, expected, accuracy: 1e-12)
        }
    }

    func testHoldBoundaryAndElapsedLinearReleaseHaveNoEarlyStep() throws {
        var experiment = try policy()
        try late(&experiment, seconds: 0.1, at: 1)
        for now in [8.999, 9.0] {
            XCTAssertEqual(try experiment.advance(to: now).change, .none)
            XCTAssertEqual(experiment.state.allowanceSeconds, 0.02, accuracy: 1e-12)
        }
        let released = try experiment.advance(to: 13)
        XCTAssertEqual(released.change, .linearRelease)
        XCTAssertEqual(released.state.allowanceSeconds, 0.019, accuracy: 1e-12)
        XCTAssertEqual(released.state, experiment.state)
        let exhausted = try experiment.advance(to: 1000)
        XCTAssertEqual(exhausted.state.allowanceSeconds, 0)
        XCTAssertEqual(exhausted.state, experiment.state)
    }

    func testFreshLatenessDuringReleaseRestartsHoldWithoutUnboundedGrowth() throws {
        var experiment = try policy()
        try late(&experiment, seconds: 0.1, at: 1)
        try experiment.advance(to: 10) // 1 second of release, D = 0.01975.
        try late(&experiment, seconds: 0.0001, at: 10)
        for now in [17.999, 18] {
            XCTAssertEqual(try experiment.advance(to: now).state.allowanceSeconds, 0.01985, accuracy: 1e-12)
        }
        XCTAssertEqual(try experiment.advance(to: 19).state.allowanceSeconds, 0.0196, accuracy: 1e-12)
    }

    func testRateReplaySeparatesColdWarmDirectRestorationAndLinearRelease() throws {
        func replay() throws -> [ExperimentalPacingPolicy.Step] {
            var experiment = try policy(period: 1.0 / 60)
            var trace = [try late(&experiment, seconds: 0.004, at: 1)]
            trace.append(try experiment.beginRateEpoch(context: context, rateID: 2,
                fittedPeriodSeconds: 1.0 / 120, eligibility: eligible(), at: 2))
            trace.append(try late(&experiment, seconds: 0.010, at: 3))
            trace.append(try experiment.beginRateEpoch(context: context, rateID: 1,
                fittedPeriodSeconds: 1.0 / 60, eligibility: eligible(), at: 4))
            trace.append(try experiment.advance(to: 12))
            trace.append(try experiment.beginRateEpoch(context: context, rateID: 2,
                fittedPeriodSeconds: 1.0 / 120, eligibility: eligible(), at: 13))
            return trace
        }
        let trace = try replay()
        XCTAssertEqual(trace, try replay())
        XCTAssertEqual(trace[1].state.visit, .cold)
        XCTAssertEqual(trace[1].state.allowanceSeconds, 0.004, accuracy: 1e-12)
        XCTAssertEqual(trace[3].state.visit, .warm)
        XCTAssertEqual(trace[3].change, .rememberedRestoration)
        XCTAssertEqual(trace[3].state.allowanceSeconds, 0.004, accuracy: 1e-12)
        XCTAssertEqual(trace[4].change, .linearRelease)
        XCTAssertEqual(trace[4].state.allowanceSeconds, 0.00375, accuracy: 1e-12)
        XCTAssertEqual(trace[5].state.visit, .warm)
        XCTAssertEqual(trace[5].change, .rateTransition)
        XCTAssertEqual(trace[5].state.allowanceSeconds, 0.0035, accuracy: 1e-12) // Never restore upward to 0.014.
    }

    func testRememberedRatesHaveFiniteEvictionAndReturningRateSurvivesOneEntryCapacity() throws {
        var experiment = try policy(memory: 1)
        let firstVisits: [UInt64] = [2, 1]
        for id in firstVisits {
            try experiment.beginRateEpoch(context: context, rateID: id, fittedPeriodSeconds: 0.01,
                                           eligibility: eligible(), at: Double(id == 2 ? 1 : 2))
        }
        XCTAssertEqual(experiment.state.visit, .warm)
        XCTAssertEqual(experiment.state.rememberedRateCount, 1)
        let laterVisits: [UInt64] = [3, 4, 1]
        for id in laterVisits {
            try experiment.beginRateEpoch(context: context, rateID: id, fittedPeriodSeconds: 0.01,
                                           eligibility: eligible(), at: Double(id == 1 ? 7 : id))
            XCTAssertLessThanOrEqual(experiment.state.rememberedRateCount, 1)
        }
        XCTAssertEqual(experiment.state.visit, .cold)
    }

    func testPeriodAndDrawableCountReductionImmediatelyClampHorizon() throws {
        var experiment = try policy(period: 1.0 / 60)
        try late(&experiment, seconds: 0.1, at: 1)
        let periodChange = try experiment.beginRateEpoch(context: context, rateID: 1,
            fittedPeriodSeconds: 1.0 / 120, eligibility: eligible(), at: 2)
        XCTAssertEqual(periodChange.change, .capClamp)
        XCTAssertEqual(periodChange.state.allowanceSeconds, 1.0 / 60, accuracy: 1e-12)
        let poolChange = try experiment.beginRateEpoch(context: context, rateID: 1,
            fittedPeriodSeconds: 1.0 / 120, eligibility: eligible(drawables: 2), at: 3)
        XCTAssertEqual(poolChange.change, .capClamp)
        XCTAssertEqual(poolChange.state.allowanceSeconds, 1.0 / 120, accuracy: 1e-12)
    }

    func testOldRateReportsStayStaleAcrossWarmReturnAndSameContextReset() throws {
        var experiment = try policy()
        let firstEpoch = experiment.state.rateEpoch
        try late(&experiment, seconds: 0.004, at: 1)
        try experiment.beginRateEpoch(context: context, rateID: 2, fittedPeriodSeconds: 0.01,
                                       eligibility: eligible(), at: 2)
        let before = experiment.state
        let stale = try experiment.observe(.apiReported(targetSeconds: 2, presentedSeconds: 2.1, attributable: true),
            context: context, rateEpoch: firstEpoch, at: 100)
        XCTAssertEqual(stale.observation, .staleRate)
        XCTAssertEqual(experiment.state, before) // Even its clock did not advance.
        XCTAssertEqual(try experiment.plan(mappedSourceTimeSeconds: 2, renderEstimateSeconds: 0,
            context: context, rateEpoch: firstEpoch, at: 100).status, .staleRate)
        try experiment.beginRateEpoch(context: context, rateID: 1, fittedPeriodSeconds: 0.01,
                                       eligibility: eligible(), at: 3)
        XCTAssertEqual(experiment.state.visit, .warm)
        XCTAssertNotEqual(experiment.state.rateEpoch, firstEpoch)
        XCTAssertEqual(try experiment.observe(.censored, context: context, rateEpoch: firstEpoch, at: 100).observation, .staleRate)
        let warmEpoch = experiment.state.rateEpoch
        try experiment.reset(context: context, at: 4)
        try experiment.beginRateEpoch(context: context, rateID: 1, fittedPeriodSeconds: 0.01,
                                       eligibility: eligible(), at: 5)
        XCTAssertNotEqual(experiment.state.rateEpoch, warmEpoch)
        XCTAssertEqual(try experiment.observe(.censored, context: context, rateEpoch: warmEpoch, at: 100).observation, .staleRate)
    }

    func testGenerationDisplayHDRAndDiscontinuityRetireAllLearningAndRejectOldReports() throws {
        let replacements: [ExperimentalPacingPolicy.Context] = [
            .init(generation: 2, displayEpoch: 1, hdrEpoch: 1, discontinuityEpoch: 1),
            .init(generation: 1, displayEpoch: 2, hdrEpoch: 1, discontinuityEpoch: 1),
            .init(generation: 1, displayEpoch: 1, hdrEpoch: 2, discontinuityEpoch: 1),
            .init(generation: 1, displayEpoch: 1, hdrEpoch: 1, discontinuityEpoch: 2)
        ]
        for replacement in replacements {
            var experiment = try policy()
            try late(&experiment, seconds: 0.01, at: 1)
            try experiment.beginRateEpoch(context: context, rateID: 2, fittedPeriodSeconds: 0.01,
                                           eligibility: eligible(), at: 2)
            let fresh = try experiment.beginRateEpoch(context: replacement, rateID: 1, fittedPeriodSeconds: 0.01,
                                                       eligibility: eligible(), at: 3)
            XCTAssertEqual(fresh.state.allowanceSeconds, 0)
            XCTAssertEqual(fresh.state.rememberedRateCount, 0)
            XCTAssertEqual(fresh.state.visit, .cold)
            let stale = try late(&experiment, seconds: 0.1, at: 4)
            XCTAssertEqual(stale.observation, .staleContext)
            XCTAssertEqual(stale.state, fresh.state)
            XCTAssertEqual(try experiment.plan(mappedSourceTimeSeconds: 4, renderEstimateSeconds: 0,
                                               context: context, rateEpoch: experiment.state.rateEpoch, at: 4).status, .staleContext)
        }
    }

    func testEvidenceWithdrawalAndExplicitResetCannotResurrectLearnedDemand() throws {
        var experiment = try policy()
        try late(&experiment, seconds: 0.02, at: 1)
        var missing = eligible(); missing.measurementsComplete = false
        try experiment.beginRateEpoch(context: context, rateID: 1, fittedPeriodSeconds: 0.01,
                                       eligibility: missing, at: 2)
        XCTAssertEqual(experiment.state.allowanceSeconds, 0)
        try experiment.beginRateEpoch(context: context, rateID: 1, fittedPeriodSeconds: 0.01,
                                       eligibility: eligible(), at: 3)
        XCTAssertEqual(experiment.state.visit, .cold)
        XCTAssertEqual(experiment.state.allowanceSeconds, 0)
        try late(&experiment, seconds: 0.02, at: 4)
        try experiment.reset(context: context, at: 5)
        XCTAssertEqual(experiment.state.assessment.disposition, .defer)
        XCTAssertEqual(experiment.state.rememberedRateCount, 0)
        XCTAssertNil(try experiment.plan(mappedSourceTimeSeconds: 6, renderEstimateSeconds: 0,
                                         context: context, rateEpoch: experiment.state.rateEpoch, at: 6).targetSeconds)
    }

    func testPlayoutUsesMappedRTPPlusAllowanceOrImmediateRenderReadiness() throws {
        var experiment = try policy()
        try late(&experiment, seconds: 0.01, at: 1)
        let ahead = try experiment.plan(mappedSourceTimeSeconds: 2, renderEstimateSeconds: 0.002,
                                        context: context, rateEpoch: experiment.state.rateEpoch, at: 1)
        XCTAssertEqual(ahead.status, .ready)
        XCTAssertEqual(try XCTUnwrap(ahead.targetSeconds), 2.01, accuracy: 1e-12)
        XCTAssertEqual(ahead.lateFrame, false)
        let behind = try experiment.plan(mappedSourceTimeSeconds: 1, renderEstimateSeconds: 0.002,
                                         context: context, rateEpoch: experiment.state.rateEpoch, at: 2)
        XCTAssertEqual(try XCTUnwrap(behind.targetSeconds), 2.002, accuracy: 1e-12)
        XCTAssertEqual(behind.lateFrame, true)
    }

    func testNominalHorizonDoesNotInferPresentationOrDrawableProgressFromElapsedTime() throws {
        var experiment = try policy()
        try late(&experiment, seconds: 0.1, at: 1)
        // No feedback arrives for far longer than the horizon or drawable timeout.
        let result = try experiment.advance(to: 100)
        XCTAssertEqual(result.change, .linearRelease)
        XCTAssertNil(result.observation)
        XCTAssertEqual(result.state.allowanceSeconds, 0)
        // The result is only allowance state: no presented count or ownership
        // resolution is fabricated. Native timeout/lifetime handling is separate.
        XCTAssertEqual(result.state.context, context)
    }

    func testInvalidInputsAreExplicitAndRejectedWithoutPartialStateChanges() throws {
        for hold in [-1.0, .nan, .infinity] {
            XCTAssertThrowsError(try ExperimentalPacingPolicy.Configuration(holdSeconds: hold))
        }
        for release in [0.0, -1, .nan, .infinity] {
            XCTAssertThrowsError(try ExperimentalPacingPolicy.Configuration(releaseSecondsPerSecond: release))
        }
        for capacity in [0, 65, Int.max] {
            XCTAssertThrowsError(try ExperimentalPacingPolicy.Configuration(rememberedRateCapacity: capacity))
        }
        var experiment = try policy()
        try late(&experiment, seconds: 0.01, at: 1)
        let original = experiment.state
        for time in [-1.0, 0.5, .nan, .infinity] {
            XCTAssertThrowsError(try experiment.advance(to: time))
            XCTAssertEqual(experiment.state, original)
        }
        for period in [0.0, -1, .nan, .infinity, Double.greatestFiniteMagnitude] {
            XCTAssertThrowsError(try experiment.beginRateEpoch(context: context, rateID: 2,
                fittedPeriodSeconds: period, eligibility: eligible(), at: 2))
            XCTAssertEqual(experiment.state, original)
        }
        let invalidReports: [ExperimentalPacingPolicy.PresentationEvidence] = [
            .apiReported(targetSeconds: .nan, presentedSeconds: 1, attributable: true),
            .apiReported(targetSeconds: 1, presentedSeconds: .infinity, attributable: true),
            .apiReported(targetSeconds: 1, presentedSeconds: 0, attributable: true),
            .apiReported(targetSeconds: 1, presentedSeconds: 3, attributable: true)
        ]
        for report in invalidReports {
            XCTAssertThrowsError(try experiment.observe(report, context: context, rateEpoch: experiment.state.rateEpoch, at: 2))
            XCTAssertEqual(experiment.state, original)
        }
        XCTAssertThrowsError(try experiment.plan(mappedSourceTimeSeconds: .nan, renderEstimateSeconds: 0,
                                                 context: context, rateEpoch: experiment.state.rateEpoch, at: 2))
        XCTAssertThrowsError(try experiment.plan(mappedSourceTimeSeconds: 2, renderEstimateSeconds: -1,
                                                 context: context, rateEpoch: experiment.state.rateEpoch, at: 2))
        XCTAssertThrowsError(try experiment.plan(mappedSourceTimeSeconds: 2,
            renderEstimateSeconds: .greatestFiniteMagnitude, context: context,
            rateEpoch: experiment.state.rateEpoch, at: .greatestFiniteMagnitude))
        XCTAssertEqual(experiment.state, original)
    }
}
