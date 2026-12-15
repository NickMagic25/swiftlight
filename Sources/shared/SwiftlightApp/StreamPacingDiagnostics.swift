import Foundation
import SwiftlightCore
import os

/// Explicit local trial configuration. No Settings value or pacing default is changed.
enum StreamPacingDiagnostics {
    enum ConfigurationError: Error, Equatable { case unsupportedProfile }
    private static let logger = Logger(subsystem: "net.edrisil.swiftlight", category: "PacingCapture")
    static func plan(environment: [String: String] = ProcessInfo.processInfo.environment) -> PacingCapturePlan? {
        do { return try configuration(environment: environment) }
        catch {
            // Do not echo an arbitrary environment value into diagnostics.
            logger.error("Pacing capture disabled: unsupportedProfile. No default profile was substituted.")
            return nil
        }
    }
    static func configuration(environment: [String: String]) throws -> PacingCapturePlan? {
        #if DEBUG || SWIFTLIGHT_BENCHMARK_CAPTURE
        guard environment["SWIFTLIGHT_PACING_CAPTURE"] == "1" else { return nil }
        let budgets: PacingCaptureBudgets
        switch environment["SWIFTLIGHT_PACING_PROFILE"] {
        case nil: budgets = .init()
        case "benchmark240-v1": budgets = .benchmark240V1
        default: throw ConfigurationError.unsupportedProfile
        }
        let display = PacingDisplayCase(rawValue: environment["SWIFTLIGHT_PACING_DISPLAY_CASE"] ?? "") ?? .unclassified
        let referenceKind = PacingReferenceKind(rawValue: environment["SWIFTLIGHT_PACING_REFERENCE"] ?? "") ?? .unavailable
        let slot = environment["SWIFTLIGHT_PACING_SLOT_SECONDS"].flatMap(Double.init).flatMap {
            $0.isFinite && $0 >= 1.0 / 1_000 && $0 <= 1 ? $0 : nil
        }
        let mobile = display == .iPadPro || display == .iPhoneProMotion
        let reference = PacingCadenceReference(kind: referenceKind, slotSeconds: slot,
            inferred: (mobile && referenceKind == .quantized) || environment["SWIFTLIGHT_PACING_REFERENCE_INFERRED"] == "1",
            feasible: environment["SWIFTLIGHT_PACING_REFERENCE_FEASIBLE"] == "1")
        let repetition = environment["SWIFTLIGHT_PACING_REPETITION"].flatMap(Int.init) ?? 1
        return PacingCapturePlan(displayCase: display, reference: reference,
            kind: PacingRunKind(rawValue: environment["SWIFTLIGHT_PACING_RUN_KIND"] ?? "") ?? .steady,
            evidenceKind: .liveAPIReported, repetition: (1...3).contains(repetition) ? repetition : 1, budgets: budgets)
        #else
        return nil
        #endif
    }
}
