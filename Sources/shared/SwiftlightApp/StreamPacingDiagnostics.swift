import Foundation
import SwiftlightCore

/// Explicit local debug trial configuration. No Settings value or pacing default is changed.
enum StreamPacingDiagnostics {
    static func plan(environment: [String: String] = ProcessInfo.processInfo.environment) -> PacingCapturePlan? {
        #if DEBUG
        guard environment["SWIFTLIGHT_PACING_CAPTURE"] == "1" else { return nil }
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
            evidenceKind: .liveAPIReported, repetition: (1...3).contains(repetition) ? repetition : 1)
        #else
        return nil
        #endif
    }
}
