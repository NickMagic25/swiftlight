import XCTest
import SwiftlightCore
@testable import SwiftlightApp

final class PacingDiagnosticsTests: XCTestCase {
    func testOrdinaryOrMistypedFlagsDoNotEnableCapture() {
        XCTAssertNil(StreamPacingDiagnostics.plan(environment: [:]))
        XCTAssertNil(StreamPacingDiagnostics.plan(environment: ["SWIFTLIGHT_PACING_CAPTURE": "true"]))
        XCTAssertNil(StreamPacingDiagnostics.plan(environment: ["SWIFTLIGHT_PACING_CAPTURE": "0"]))
    }
    #if DEBUG || SWIFTLIGHT_BENCHMARK_CAPTURE
    func testExplicitBenchmarkProfileUsesTheExactVersionedCoreBudget() throws {
        let plan = try XCTUnwrap(StreamPacingDiagnostics.configuration(environment: [
            "SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_PROFILE": "benchmark240-v1"
        ]))
        let expected = PacingCaptureBudgets.benchmark240V1
        XCTAssertEqual(plan.budgets.frameRecords, expected.frameRecords)
        XCTAssertEqual(plan.budgets.pendingJoins, expected.pendingJoins)
        XCTAssertEqual(plan.budgets.dedupKeys, expected.dedupKeys)
        XCTAssertEqual(plan.budgets.presentationAttempts, expected.presentationAttempts)
        XCTAssertEqual(plan.budgets.metadataEntries, expected.metadataEntries)
        XCTAssertEqual(plan.budgets.aggregateBins, expected.aggregateBins)
        XCTAssertEqual(plan.budgets.maximumDurationSeconds, expected.maximumDurationSeconds)
    }
    func testUnknownOrEmptyProfileDoesNotSilentlyUseDefaultBudgets() {
        for profile in ["", "benchmark240-v2", "benchmark240-v1 ", "Benchmark240-v1"] {
            let environment = ["SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_PROFILE": profile]
            XCTAssertThrowsError(try StreamPacingDiagnostics.configuration(environment: environment)) {
                XCTAssertEqual($0 as? StreamPacingDiagnostics.ConfigurationError, .unsupportedProfile)
            }
            XCTAssertNil(StreamPacingDiagnostics.plan(environment: environment))
        }
    }
    func testExplicitTrialDoesNotInventDisplayOrReferenceEvidence() throws {
        let plan = try XCTUnwrap(StreamPacingDiagnostics.plan(environment: ["SWIFTLIGHT_PACING_CAPTURE": "1"]))
        XCTAssertEqual(plan.displayCase, .unclassified)
        XCTAssertEqual(plan.reference.kind, .unavailable)
        XCTAssertFalse(plan.reference.feasible)
        XCTAssertEqual(plan.evidenceKind, .liveAPIReported)
        XCTAssertEqual(plan.warmupSeconds, 120)
        XCTAssertEqual(plan.requiredEligibleSeconds, 300)
        XCTAssertEqual(plan.budgets.frameRecords, 65_536)
    }
    func testEveryDisplayCaseIsExplicitAndMobileSlotsRemainInferred() throws {
        for display in PacingDisplayCase.allCases {
            let plan = try XCTUnwrap(StreamPacingDiagnostics.plan(environment: [
                "SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_DISPLAY_CASE": display.rawValue,
                "SWIFTLIGHT_PACING_REFERENCE": "quantized", "SWIFTLIGHT_PACING_SLOT_SECONDS": "0.008333333333333333",
                "SWIFTLIGHT_PACING_REFERENCE_INFERRED": "0", "SWIFTLIGHT_PACING_REFERENCE_FEASIBLE": "1"
            ]))
            XCTAssertEqual(plan.displayCase, display)
            XCTAssertEqual(plan.reference.inferred, display == .iPadPro || display == .iPhoneProMotion)
            XCTAssertEqual(try XCTUnwrap(plan.reference.slotSeconds), 1.0 / 120, accuracy: 1e-12)
            XCTAssertTrue(plan.reference.feasible)
        }
    }
    func testMalformedSlotAndTrialValuesStayUnavailableOrConservative() throws {
        for slot in ["nan", "inf", "0", "-1", "2", "1e999", "not-a-number"] {
            let plan = try XCTUnwrap(StreamPacingDiagnostics.plan(environment: [
                "SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_SLOT_SECONDS": slot,
                "SWIFTLIGHT_PACING_DISPLAY_CASE": "arbitrary-machine-name",
                "SWIFTLIGHT_PACING_REFERENCE": "assume-120", "SWIFTLIGHT_PACING_REPETITION": "999",
                "SWIFTLIGHT_PACING_RUN_KIND": "unknown"
            ]))
            XCTAssertNil(plan.reference.slotSeconds)
            XCTAssertEqual(plan.reference.kind, .unavailable)
            XCTAssertEqual(plan.displayCase, .unclassified)
            XCTAssertEqual(plan.repetition, 1)
            XCTAssertEqual(plan.kind, .steady)
        }
    }
    func testTransitionPlanUsesTheExistingAuthoredEpochWindow() throws {
        let plan = try XCTUnwrap(StreamPacingDiagnostics.plan(environment: [
            "SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_RUN_KIND": "transition",
            "SWIFTLIGHT_PACING_REPETITION": "3"
        ]))
        XCTAssertEqual(plan.kind, .transition)
        XCTAssertEqual(plan.requiredEligibleSeconds, 120)
        XCTAssertEqual(plan.repetition, 3)
    }
    #else
    func testOrdinaryReleaseCannotEnableCaptureThroughRuntimeFlags() {
        XCTAssertNil(StreamPacingDiagnostics.plan(environment: ["SWIFTLIGHT_PACING_CAPTURE": "1"]))
        XCTAssertNil(StreamPacingDiagnostics.plan(environment: [
            "SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_PROFILE": "benchmark240-v1"
        ]))
    }
    #endif
}
