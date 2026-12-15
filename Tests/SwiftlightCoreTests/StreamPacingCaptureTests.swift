import XCTest
import Foundation
@testable import SwiftlightCore

final class StreamPacingCaptureTests: XCTestCase {
    private func source(_ state: inout PacingCaptureState, id: UInt64, at time: Double) throws -> PacingFrameToken {
        try XCTUnwrap(state.observeSource(hostFrameID: id, rtpTimestamp: UInt32(truncatingIfNeeded: id * 750), at: time,
            firstPacketSeconds: time, enqueueSeconds: time + 0.001))
    }
    private func attempt(_ state: inout PacingCaptureState, _ frame: PacingFrameToken, id: UInt64 = 1) throws -> PacingAttemptToken {
        try XCTUnwrap(state.submitted(frame, renderSubmissionID: id, drawableID: id,
            selectedLocalSeconds: 10.01, commitLocalSeconds: 10.011))
    }
    private func present(_ state: inout PacingCaptureState, _ attempt: PacingAttemptToken, time: Double) {
        state.presented(attempt, at: time + 100, localSeconds: time,
            calibrationUncertaintySeconds: 0.000001, callbackLocalSeconds: time + 0.001)
    }

    func testOverlappingStagesNeverBecomeAdditionalTerminalFrames() throws {
        var state = PacingCaptureState(plan: .init(warmupSeconds: 0))
        for id in UInt64(0)..<100 {
            let time = 10 + Double(id) / 120
            let frame = try source(&state, id: id, at: time)
            state.admitted(frame, at: time + 0.001)
            state.decoded(frame, generation: 7, at: time + 0.002)
            let submission = try attempt(&state, frame, id: id)
            present(&state, submission, time: time + 0.004)
        }
        let result = state.capture(at: 11, finish: true)
        XCTAssertEqual(result.frames.count, 100)
        XCTAssertEqual(result.frames.filter(\.admitted).count, 100)
        XCTAssertEqual(result.frames.filter(\.decoded).count, 100)
        XCTAssertEqual(result.frames.filter { $0.terminal == .presented }.count, 100)
        XCTAssertEqual(result.frames.compactMap(\.terminal).count, 100)
    }

    func testInlineCompletionThenAdmissionPreservesOneIdentityAndBothStages() throws {
        var state = PacingCaptureState()
        let frame = try source(&state, id: 12, at: 10)
        state.decoded(frame, generation: 9, at: 10.002)
        state.admitted(frame, at: nil)
        state.admitted(frame, at: 10.001)
        let result = state.capture(at: 10.1).frames[0]
        XCTAssertEqual(result.identity, .init(sessionEpoch: 0, generation: 9, hostFrameID: 12))
        XCTAssertTrue(result.admitted); XCTAssertTrue(result.decoded)
        XCTAssertEqual(result.admissionSeconds, 10.001)
        XCTAssertEqual(result.decodeCompleteSeconds, 10.002)
    }

    func testGPUAndPresentationCallbackOrderProduceTheSameEvidence() throws {
        func run(presentationFirst: Bool) throws -> PacingCaptureSnapshot {
            var state = PacingCaptureState()
            let frame = try source(&state, id: 1, at: 10)
            let submission = try attempt(&state, frame)
            if presentationFirst { present(&state, submission, time: 10.02) }
            state.gpuCompleted(submission, at: 10.015, succeeded: true)
            if !presentationFirst { present(&state, submission, time: 10.02) }
            return state.capture(at: 10.03, finish: true)
        }
        let a = try run(presentationFirst: true), b = try run(presentationFirst: false)
        XCTAssertEqual(a.frames[0].terminal, b.frames[0].terminal)
        XCTAssertEqual(a.presentations[0].presentedLocalSeconds, b.presentations[0].presentedLocalSeconds)
        XCTAssertEqual(a.presentations[0].gpuCompleteLocalSeconds, b.presentations[0].gpuCompleteLocalSeconds)
    }

    func testZeroAndTimeoutStayDistinctAndLateCallbackCannotReviveCensoring() throws {
        var state = PacingCaptureState()
        let zero = try source(&state, id: 1, at: 10)
        let missing = try source(&state, id: 2, at: 10.01)
        let a = try attempt(&state, zero), b = try attempt(&state, missing, id: 2)
        state.presented(a, at: 0, localSeconds: nil, calibrationUncertaintySeconds: nil, callbackLocalSeconds: 10.02)
        // No intervening source frame advances the timeout: the raw callback must do so itself.
        present(&state, b, time: 12.1)
        let result = state.capture(at: 12.2, finish: true)
        XCTAssertEqual(result.frames[0].terminal, .explicitZeroPresentation)
        XCTAssertEqual(result.frames[0].zeroPresentationReports, 1)
        XCTAssertEqual(result.frames[1].terminal, .censored)
        XCTAssertNil(result.frames[1].firstPositiveAttempt)
        XCTAssertEqual(result.latePresentationReports, 1)
    }

    func testRepeatsAreDistinctAttemptsAndDuplicateCallbackDoesNotDoubleCount() throws {
        var state = PacingCaptureState()
        let frame = try source(&state, id: 1, at: 10)
        let first = try attempt(&state, frame)
        present(&state, first, time: 10.01); present(&state, first, time: 10.01)
        let second = try attempt(&state, frame, id: 2)
        present(&state, second, time: 10.02)
        let result = state.capture(at: 10.03)
        XCTAssertEqual(result.frames.count, 1)
        XCTAssertEqual(result.frames[0].repeatPresentations, 1)
        XCTAssertEqual(result.frames[0].firstPositiveAttempt, first.index)
    }

    func testSelectionDiscardRequiresExactGenerationAndNoPriorAttemptOrTerminal() throws {
        var state = PacingCaptureState(plan: .init(warmupSeconds: 0))
        let fresh = try source(&state, id: 1, at: 10)
        state.decoded(fresh, generation: 7, at: 10.001)
        state.discardBeforeRender(fresh, generation: 8)
        state.discardBeforeRender(.init(index: fresh.index, epoch: fresh.epoch + 1), generation: 7)
        XCTAssertNil(state.capture(at: 10.01).frames[0].terminal)
        state.discardBeforeRender(fresh, generation: 7)
        state.discardBeforeRender(fresh, generation: 7)
        let pendingFrame = try source(&state, id: 2, at: 10.02)
        state.decoded(pendingFrame, generation: 7, at: 10.021)
        let submission = try attempt(&state, pendingFrame)
        state.discardBeforeRender(pendingFrame, generation: 7)
        XCTAssertNil(state.capture(at: 10.03).frames[1].terminal)
        present(&state, submission, time: 10.04)
        state.discardBeforeRender(pendingFrame, generation: 7)
        let failed = try source(&state, id: 3, at: 10.05)
        state.decoded(failed, generation: 7, at: 10.051)
        state.terminate(failed, reason: .renderFailure)
        state.discardBeforeRender(failed, generation: 7)
        let result = state.capture(at: 10.1, finish: true)
        XCTAssertEqual(result.frames.map(\.terminal), [.selectionReplaced, .presented, .renderFailure])
        XCTAssertEqual(result.frames.count, 3)
        XCTAssertEqual(result.presentations.count, 1)
        XCTAssertEqual(result.frames[1].repeatPresentations, 0)
    }

    func testSelectionDiscardKeepsOldEpochAndCensoringSeparateAndSchemaOneReadable() throws {
        var state = PacingCaptureState(plan: .init(warmupSeconds: 0))
        let old = try source(&state, id: 1, at: 10)
        state.decoded(old, generation: 7, at: 10.001)
        state.beginEpoch(at: 10.01)
        let current = try source(&state, id: 1, at: 10.02)
        state.decoded(current, generation: 8, at: 10.021)
        state.discardBeforeRender(old, generation: 8)
        state.discardBeforeRender(old, generation: 7)
        XCTAssertNil(state.capture(at: 10.03).frames[1].terminal)
        state.advance(to: 12.1)
        state.discardBeforeRender(current, generation: 8)
        let result = state.capture(at: 12.2, finish: true)
        XCTAssertEqual(result.frames.map(\.terminal), [.selectionReplaced, .censored])
        // The new marker is private: an ordinary schema-1 snapshot round-trips
        // without an additional required field in any encoded frame record.
        var legacy = result
        legacy.frames[0].terminal = .mailboxReplaced
        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(PacingCaptureSnapshot.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.frames.map(\.terminal), [.mailboxReplaced, .censored])
    }

    func testSessionEpochReuseCannotJoinTheNewFrameToAnOldCallback() throws {
        var state = PacingCaptureState()
        let old = try source(&state, id: 5, at: 10)
        let oldAttempt = try attempt(&state, old)
        state.bindGeneration(old, generation: 1)
        state.beginEpoch(at: 10.01)
        let new = try source(&state, id: 5, at: 10.02)
        state.bindGeneration(new, generation: 2)
        present(&state, oldAttempt, time: 10.03)
        let result = state.capture(at: 10.04)
        XCTAssertNotEqual(result.frames[0].identity, result.frames[1].identity)
        XCTAssertEqual(result.frames[0].terminal, .presented)
        XCTAssertNil(result.frames[1].terminal)
    }

    func testContradictoryNativeGenerationStopsInsteadOfRekeyingEvidence() throws {
        var state = PacingCaptureState()
        let frame = try source(&state, id: 1, at: 10)
        state.bindGeneration(frame, generation: 1)
        state.bindGeneration(frame, generation: 2)
        let result = state.capture(at: 11)
        XCTAssertEqual(result.stopReason, .identityConflict)
        XCTAssertEqual(result.frames[0].generation, 1)
    }

    func testRetryIdentityCannotSilentlyReplaceItsDeclaredSourceSchedule() throws {
        var state = PacingCaptureState()
        let original = try XCTUnwrap(state.observeSource(hostFrameID: 7, rtpTimestamp: 1_500, at: 10))
        XCTAssertEqual(state.observeSource(hostFrameID: 7, rtpTimestamp: 1_500, at: 10.01), original)
        XCTAssertNil(state.observeSource(hostFrameID: 7, rtpTimestamp: 3_000, at: 10.02))
        let result = state.capture(at: 11)
        XCTAssertEqual(result.stopReason, .identityConflict)
        XCTAssertEqual(result.frames.count, 1)
        XCTAssertEqual(result.frames[0].rtpTimestamp, 1_500)
    }

    func testCaptureStopsAtEveryIndependentStoreBudgetAndKeepsItsPrefix() throws {
        for (budget, expected) in [
            (PacingCaptureBudgets(frameRecords: 1), PacingCaptureStopReason.frameCapacity),
            (.init(pendingJoins: 1), .pendingCapacity),
            (.init(dedupKeys: 1), .dedupCapacity),
            (.init(aggregateBins: 1), .aggregateCapacity),
            (.init(maximumDurationSeconds: 1), .durationCapacity)
        ] {
            var state = PacingCaptureState(plan: .init(budgets: budget))
            _ = try source(&state, id: 1, at: 10)
            XCTAssertNil(state.observeSource(hostFrameID: 2, rtpTimestamp: 1_500, at: 11.01))
            let before = state.capture(at: 12)
            XCTAssertEqual(before.stopReason, expected)
            state.beginEpoch(at: 13)
            state.runtime(.init(seconds: 13, kind: .thermal, thermalState: 2))
            XCTAssertNil(state.observeSource(hostFrameID: 3, rtpTimestamp: 2_250, at: 13))
            let after = state.capture(at: 14, finish: true)
            XCTAssertEqual(after.frames.count, before.frames.count)
            XCTAssertEqual(after.runtime.count, before.runtime.count)
            XCTAssertEqual(after.aggregates.count, before.aggregates.count)
            XCTAssertEqual(after.endSeconds, before.endSeconds)
        }
    }

    func testAttemptAndMetadataCapsStopTheirSideStoresToo() throws {
        var attempts = PacingCaptureState(plan: .init(budgets: .init(presentationAttempts: 1)))
        let frame = try source(&attempts, id: 1, at: 10)
        _ = try attempt(&attempts, frame)
        XCTAssertNil(attempts.submitted(frame, renderSubmissionID: 2, drawableID: nil, selectedLocalSeconds: nil, commitLocalSeconds: nil))
        XCTAssertEqual(attempts.capture(at: 11).stopReason, .attemptCapacity)
        var metadata = PacingCaptureState(plan: .init(budgets: .init(metadataEntries: 1)))
        metadata.beginEpoch(at: 10)
        metadata.exclude(.init(startSeconds: 10, endSeconds: 11, reason: .hdrChange))
        let result = metadata.capture(at: 12)
        XCTAssertEqual(result.stopReason, .metadataCapacity)
        XCTAssertEqual(result.runtime.count, 1)
        XCTAssertTrue(result.exclusions.isEmpty)
    }

    func testPublicDecodedBudgetsCannotBypassTheFiniteReducerBoundary() throws {
        var plan = PacingCapturePlan()
        plan.budgets.frameRecords = .max; plan.budgets.pendingJoins = -1
        plan.budgets.aggregateBins = .max; plan.budgets.maximumDurationSeconds = .nan
        plan.requiredEligibleSeconds = .infinity
        var state = PacingCaptureState(plan: plan)
        let result = state.capture(at: 10)
        XCTAssertEqual(result.plan.budgets.frameRecords, 262_144)
        XCTAssertEqual(result.plan.budgets.pendingJoins, 1)
        XCTAssertEqual(result.plan.budgets.aggregateBins, 65_537)
        XCTAssertEqual(result.plan.budgets.maximumDurationSeconds, 1_200)
        XCTAssertEqual(result.plan.requiredEligibleSeconds, 300)
        XCTAssertNoThrow(try JSONEncoder().encode(result))
    }

    func testIdleStreamStillStopsAtTheDeclaredDurationBeforeRecordingMoreMetadata() throws {
        var state = PacingCaptureState(plan: .init(budgets: .init(maximumDurationSeconds: 3)))
        _ = try source(&state, id: 1, at: 10)
        state.runtime(.init(seconds: 20, kind: .thermal, thermalState: 2))
        let result = state.capture(at: 21, finish: true)
        XCTAssertEqual(result.stopReason, .durationCapacity)
        XCTAssertEqual(result.endSeconds, 13)
        XCTAssertEqual(result.frames[0].terminal, .censored)
        XCTAssertTrue(result.runtime.isEmpty)
    }

    func testMalformedClockStopsWithSerializableUnavailableData() throws {
        var state = PacingCaptureState()
        _ = try source(&state, id: 1, at: 10)
        XCTAssertNil(state.observeSource(hostFrameID: 2, rtpTimestamp: 1, at: .nan))
        let result = state.capture(at: .nan)
        XCTAssertEqual(result.stopReason, .invalidClock)
        XCTAssertTrue(try XCTUnwrap(result.endSeconds).isFinite)
        XCTAssertNoThrow(try JSONEncoder().encode(result))
    }

    func testFinishDoesNotInventZeroForUnresolvedTeardownOrResumeAfterIt() throws {
        var state = PacingCaptureState()
        let frame = try source(&state, id: 1, at: 10)
        let submission = try attempt(&state, frame)
        let frozen = state.capture(at: 10.01, finish: true)
        present(&state, submission, time: 10.02)
        let after = state.capture(at: 11)
        XCTAssertTrue(after.finished)
        XCTAssertEqual(after.frames[0].terminal, .unknown)
        XCTAssertEqual(after.frames[0].zeroPresentationReports, 0)
        XCTAssertEqual(after.endSeconds, frozen.endSeconds)
    }

    func testBenchmark240V1IsExplicitAndOrdinaryDefaultsStayUnchanged() {
        let ordinary = PacingCaptureBudgets(), benchmark = PacingCaptureBudgets.benchmark240V1
        XCTAssertEqual(ordinary.frameRecords, 65_536)
        XCTAssertEqual(ordinary.pendingJoins, 65_536)
        XCTAssertEqual(ordinary.dedupKeys, 65_536)
        XCTAssertEqual(ordinary.presentationAttempts, 65_536)
        XCTAssertEqual(ordinary.metadataEntries, 65_536)
        XCTAssertEqual(ordinary.aggregateBins, 65_537)
        XCTAssertEqual(ordinary.maximumDurationSeconds, 1_200)
        XCTAssertEqual(benchmark.frameRecords, 262_144)
        XCTAssertEqual(benchmark.pendingJoins, 262_144)
        XCTAssertEqual(benchmark.dedupKeys, 262_144)
        XCTAssertEqual(benchmark.presentationAttempts, 524_288)
        XCTAssertEqual(benchmark.metadataEntries, 65_536)
        XCTAssertEqual(benchmark.aggregateBins, 901)
        XCTAssertEqual(benchmark.maximumDurationSeconds, 900)
    }

    func testBenchmark240V1CollectsAComplete421SecondRunThroughTheProductionEvaluator() throws {
        let fps = 240.0, duration = 421.0, count = 101_040
        let plan = PacingCapturePlan(displayCase: .externalAdaptiveSyncMac,
            reference: .init(kind: .continuous, feasible: true), evidenceKind: .deterministicReplay,
            warmupSeconds: 120, requiredEligibleSeconds: 300, budgets: .benchmark240V1)
        var state = PacingCaptureState(plan: plan)
        state.runtime(.init(seconds: 10, kind: .display, display: .init(
            minimumRefreshInterval: 1 / fps, maximumRefreshInterval: 1 / 48,
            updateGranularity: 0, maximumFramesPerSecond: 240, fullScreen: true)))
        state.runtime(.init(seconds: 10, kind: .power, lowPowerMode: false))
        state.runtime(.init(seconds: 10, kind: .thermal, thermalState: 0))
        var firstToken: PacingFrameToken?
        for index in 0..<count {
            let time = 10 + Double(index) / fps, id = UInt64(index)
            let frame = try XCTUnwrap(state.observeSource(hostFrameID: id,
                rtpTimestamp: UInt32(index * 375), at: time, firstPacketSeconds: time,
                enqueueSeconds: time + 0.0001))
            if index == 0 { firstToken = frame }
            state.admitted(frame, at: time + 0.00015)
            state.decoded(frame, generation: 7, at: time + 0.0002)
            let attempt = try XCTUnwrap(state.submitted(frame, renderSubmissionID: id, drawableID: id,
                selectedLocalSeconds: time + 0.0003, commitLocalSeconds: time + 0.0004))
            state.gpuCompleted(attempt, at: time + 0.0005, succeeded: true)
            state.presented(attempt, at: time + 1_000.0006, localSeconds: time + 0.0006,
                calibrationUncertaintySeconds: 0.000001, callbackLocalSeconds: time + 0.0007)
        }
        // The oldest key is still retained, not overwritten or forgotten between chunks.
        XCTAssertEqual(state.observeSource(hostFrameID: 0, rtpTimestamp: 0, at: 10 + duration), firstToken)
        let capture = state.capture(at: 10 + duration, finish: true)
        XCTAssertTrue(capture.finished)
        XCTAssertNil(capture.stopReason)
        XCTAssertNil(capture.truncatedAfterSeconds)
        XCTAssertEqual(capture.frames.count, count)
        XCTAssertEqual(capture.presentations.count, count)
        XCTAssertEqual(capture.frames.first?.hostFrameID, 0)
        XCTAssertEqual(capture.frames.last?.hostFrameID, UInt64(count - 1))
        XCTAssertEqual(capture.frames.last?.firstPositiveAttempt, count - 1)
        XCTAssertEqual(capture.aggregates.count, 421)
        let evaluation = PacingRunEvaluation.evaluate(capture)
        XCTAssertEqual(evaluation.accounting.intendedFrames, UInt64(count))
        XCTAssertEqual(evaluation.accounting.terminalFrames, UInt64(count))
        XCTAssertEqual(evaluation.accounting.terminals[.presented], UInt64(count))
        XCTAssertEqual(evaluation.accounting.terminals[.missingBeforeDecode, default: 0], 0)
        XCTAssertEqual(evaluation.scoredAccounting.coverage, 1)
        XCTAssertGreaterThanOrEqual(evaluation.evaluatedCadenceSeconds, 300)
        XCTAssertTrue(evaluation.prescribedWindowComplete)
        XCTAssertTrue(evaluation.passesCadence)
        XCTAssertFalse(evaluation.physicalAcceptanceEstablished)
    }

    func test240FPSOrdinaryBudgetStillStopsInsteadOfRenormalizingItsPrefix() throws {
        var state = PacingCaptureState(plan: .init(warmupSeconds: 120))
        for index in 0..<65_536 {
            let time = 10 + Double(index) / 240
            let token = try XCTUnwrap(state.observeSource(hostFrameID: UInt64(index),
                rtpTimestamp: UInt32(index * 375), at: time))
            state.terminate(token, reason: .cancelled)
        }
        XCTAssertNil(state.observeSource(hostFrameID: 65_536, rtpTimestamp: 65_536 * 375,
            at: 10 + 65_536.0 / 240))
        let capture = state.capture(at: 431, finish: true)
        XCTAssertEqual(capture.stopReason, .frameCapacity)
        XCTAssertEqual(capture.frames.count, 65_536)
        XCTAssertNotNil(capture.truncatedAfterSeconds)
        let evaluation = PacingRunEvaluation.evaluate(capture)
        XCTAssertEqual(evaluation.accounting.intendedFrames, 65_536)
        XCTAssertEqual(evaluation.accounting.terminalFrames, 65_536)
        XCTAssertFalse(evaluation.prescribedWindowComplete)
    }

    func testDecodedLargeBudgetsNormalizeEveryStoreAndSmallerCapsStillFreeze() throws {
        var plan = PacingCapturePlan(budgets: .benchmark240V1)
        plan.budgets.frameRecords = .max; plan.budgets.pendingJoins = .max
        plan.budgets.dedupKeys = .max; plan.budgets.presentationAttempts = .max
        plan.budgets.metadataEntries = .max; plan.budgets.aggregateBins = .max
        plan.budgets.maximumDurationSeconds = -1
        let decoded = try JSONDecoder().decode(PacingCapturePlan.self, from: JSONEncoder().encode(plan))
        var normalized = PacingCaptureState(plan: decoded)
        let budgets = normalized.capture(at: 10).plan.budgets
        XCTAssertEqual(budgets.frameRecords, 262_144)
        XCTAssertEqual(budgets.pendingJoins, 262_144)
        XCTAssertEqual(budgets.dedupKeys, 262_144)
        XCTAssertEqual(budgets.presentationAttempts, 524_288)
        XCTAssertEqual(budgets.metadataEntries, 65_536)
        XCTAssertEqual(budgets.aggregateBins, 65_537)
        XCTAssertEqual(budgets.maximumDurationSeconds, 1_200)
        var smaller = PacingCaptureBudgets.benchmark240V1
        smaller.frameRecords = 3
        var state = PacingCaptureState(plan: .init(budgets: smaller))
        for id in UInt64(0)..<3 {
            let token = try source(&state, id: id, at: 10 + Double(id) / 10)
            state.terminate(token, reason: .cancelled)
        }
        XCTAssertNil(state.observeSource(hostFrameID: 3, rtpTimestamp: 2_250, at: 10.3))
        let frozen = state.capture(at: 11)
        XCTAssertEqual(frozen.stopReason, .frameCapacity)
        XCTAssertEqual(frozen.frames.count, 3)
        state.runtime(.init(seconds: 12, kind: .power, lowPowerMode: true))
        XCTAssertEqual(state.capture(at: 13).runtime.count, frozen.runtime.count)
    }
}
