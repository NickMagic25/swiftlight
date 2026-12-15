import Foundation
import CommonCrypto
import Darwin

private enum AnalyzerFailure: String, Error {
    case arguments = "arguments.invalid"
    case analyzerIdentity = "manifest.identityMismatch"
    case manifestHash = "manifest.hashMismatch"
    case input = "input.unavailable"
    case inputTooLarge = "input.tooLarge"
    case inputChanged = "input.changedDuringRead"
    case invalidCapture = "capture.invalid"
    case schema = "capture.schemaUnsupported"
    case captureHash = "capture.hashMismatch"
    case campaign = "campaign.invalid"
    case duplicateTrial = "campaign.duplicateTrial"
    case modeMismatch = "campaign.modeMismatch"
    case repetitionMismatch = "campaign.repetitionMismatch"
    case displayMismatch = "campaign.displayCaseMismatch"
    case output = "output.writeFailed"
    case outputExists = "output.exists"
    var explanation: String {
        switch self {
        case .arguments: "Use --interface, analyze or format-capture --input FILE --output NEWFILE, or compare --campaign FILE --output NEWFILE"
        case .analyzerIdentity: "The analyzer sidecar does not match its compiled build identity"
        case .manifestHash: "The analyzer executable hash differs from its sidecar"
        case .input: "Input must be a readable regular file within the declared bounds"
        case .inputTooLarge: "Input exceeds the declared byte limit"
        case .inputChanged: "Input size changed during its bounded read"
        case .invalidCapture: "Capture structure or production identity, attempt, or bounds validation failed"
        case .schema: "Only raw schema-1 pacing captures or envelopes containing schema-1 pacingCapture are supported"
        case .captureHash: "Capture bytes differ from the declared SHA256"
        case .campaign: "Campaign interface, trial labels, tokens, digests, or structure are invalid"
        case .duplicateTrial: "Each mode and repetition tuple may occur only once"
        case .modeMismatch: "A trial mode differs from its raw capture plan"
        case .repetitionMismatch: "A trial repetition differs from its raw capture plan"
        case .displayMismatch: "A trial display case differs from its raw capture plan"
        case .output: "A new output file could not be written completely"
        case .outputExists: "Output already exists; choose a new file"
        }
    }
}

private enum Limits {
    static let input = 1_073_741_824
    static let campaign = 1_048_576
    static let manifest = 65_536
    static let executable = 67_108_864
    static let trials = 9
}

/// Only declared interface fields are decoded/re-emitted. Arbitrary sidecar fields
/// and transport paths never become report fields or error messages.
private struct BuildMetadata: Codable, Equatable {
    let interface: String
    let executable: String
    let source_revision: String
    let source_sha256: [String: String]
    let source_manifest_sha256: String
    let compiler_version: String
    let flags: [String]
    let architectures: [String]
    let minimum_macos: String
    let build_configuration: String
    let max_input_bytes: Int
    let capabilities: [String]
}
private struct Manifest: Codable {
    let interface: String
    let executable: String
    let executable_sha256: String
    let source_revision: String
    let source_sha256: [String: String]
    let source_manifest_sha256: String
    let compiler_version: String
    let flags: [String]
    let architectures: [String]
    let minimum_macos: String
    let build_configuration: String
    let max_input_bytes: Int
    let capabilities: [String]
    var metadata: BuildMetadata {
        BuildMetadata(interface: interface, executable: executable, source_revision: source_revision,
            source_sha256: source_sha256, source_manifest_sha256: source_manifest_sha256,
            compiler_version: compiler_version, flags: flags, architectures: architectures,
            minimum_macos: minimum_macos, build_configuration: build_configuration, max_input_bytes: max_input_bytes,
            capabilities: capabilities)
    }
}
private struct CaptureShape: Decodable {
    struct Version: Decodable { let schemaVersion: Int }
    let schemaVersion: Int?
    let pacingCapture: Version?
}
private struct CaptureEnvelope: Decodable { let pacingCapture: PacingCaptureSnapshot? }
private struct Campaign: Decodable {
    let interface: String
    let matched_conditions_verified: Bool
    let trials: [Trial]
}
private struct Trial: Decodable {
    let mode: PacingMeasurementMode
    let repetition: Int
    let display_case: PacingDisplayCase
    let capture_path: String
    let capture_sha256: String?
    let machine_token: String?
    let display_token: String?
    let conditions_sha256: String?
    let app_executable_sha256: String?
    let app_source_sha256: String?
}
private struct TrialReport: Encodable {
    let mode: PacingMeasurementMode
    let repetition: Int
    let display_case: PacingDisplayCase
    let capture_sha256: String
    let evaluation: PacingRunEvaluation
}
private struct AnalyzeReport: Encodable {
    let analyzer_interface: String
    let executable_sha256: String
    let physical_acceptance_established = false
    let disposition = PacingExperimentDisposition.defer
    let reasons: [String]
    let capture_sha256: String
    let evaluation: PacingRunEvaluation
}
private struct CompareReport: Encodable {
    let analyzer_interface: String
    let executable_sha256: String
    let physical_acceptance_established = false
    let disposition: PacingExperimentDisposition
    let metadata_status: String
    let reasons: [String]
    let production_comparison: PacingExperimentEvaluation?
    let trials: [TrialReport]
}

private func digest(_ data: Data) -> String {
    var output = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { bytes in _ = CC_SHA256(bytes.baseAddress, CC_LONG(bytes.count), &output) }
    return output.map { String(format: "%02x", $0) }.joined()
}

private func lowerDigest(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}
private func token(_ value: String) -> Bool {
    (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
    }
}
private func unavailable(_ value: String?) -> Bool { value == nil || value == "unavailable" }

/// Pre-check the path and actual opened descriptor before allocating input Data.
/// Read in limited chunks and reject size changes/overflow, including a file that
/// grows after stat. Devices, FIFOs, directories and symlinks are unsupported.
private func readBounded(_ url: URL, limit: Int) throws -> Data {
    var before = stat()
    guard url.withUnsafeFileSystemRepresentation({ path in path.map { lstat($0, &before) } ?? -1 }) == 0,
          (before.st_mode & S_IFMT) == S_IFREG, before.st_size >= 0 else {
        throw AnalyzerFailure.input
    }
    guard before.st_size <= limit else { throw AnalyzerFailure.inputTooLarge }
    let descriptor = url.withUnsafeFileSystemRepresentation { path in
        path.map { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) } ?? -1
    }
    guard descriptor >= 0 else { throw AnalyzerFailure.input }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var opened = stat()
    guard fstat(descriptor, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
          opened.st_size >= 0 else { throw AnalyzerFailure.input }
    guard opened.st_size <= limit else { throw AnalyzerFailure.inputTooLarge }
    let expected = Int(opened.st_size)
    var data = Data()
    while data.count <= expected {
        let remaining = expected - data.count + 1
        let chunk = try handle.read(upToCount: min(65_536, remaining)) ?? Data()
        if chunk.isEmpty { break }
        guard chunk.count <= expected - data.count else { throw AnalyzerFailure.inputChanged }
        data.append(chunk)
    }
    guard data.count == expected else { throw AnalyzerFailure.inputChanged }
    return data
}

private func writeNew<T: Encodable>(_ value: T, to url: URL) throws {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    let descriptor = url.withUnsafeFileSystemRepresentation { path in
        path.map { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600)) } ?? -1
    }
    guard descriptor >= 0 else { throw errno == EEXIST ? AnalyzerFailure.outputExists : AnalyzerFailure.output }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    do {
        try handle.write(contentsOf: data)
        guard fsync(descriptor) == 0 else { throw AnalyzerFailure.output }
    } catch { throw AnalyzerFailure.output }
}

private func loadCapture(_ data: Data) throws -> PacingCaptureSnapshot {
    let decoder = JSONDecoder()
    let shape: CaptureShape
    do { shape = try decoder.decode(CaptureShape.self, from: data) }
    catch { throw AnalyzerFailure.invalidCapture }
    if let version = shape.pacingCapture {
        guard version.schemaVersion == 1 else { throw AnalyzerFailure.schema }
        do {
            guard let snapshot = try decoder.decode(CaptureEnvelope.self, from: data).pacingCapture else { throw AnalyzerFailure.schema }
            return snapshot
        } catch let failure as AnalyzerFailure { throw failure }
        catch { throw AnalyzerFailure.invalidCapture }
    }
    guard shape.schemaVersion == 1 else { throw AnalyzerFailure.schema }
    do { return try decoder.decode(PacingCaptureSnapshot.self, from: data) }
    catch { throw AnalyzerFailure.invalidCapture }
}

private func evaluateCapture(_ snapshot: PacingCaptureSnapshot) throws -> PacingRunEvaluation {
    let result = PacingRunEvaluation.evaluate(snapshot)
    let malformed: Set<PacingEvaluationReason> = [.invalidPlan, .duplicateIdentity, .invalidPresentationAttempt, .counterOverflow]
    guard malformed.isDisjoint(with: result.reasons) else { throw AnalyzerFailure.invalidCapture }
    return result
}

@main private struct PacingAnalyzer {
    static func main() {
        do { try run() }
        catch let error as AnalyzerFailure {
            FileHandle.standardError.write(Data("Pacing analyzer failed [\(error.rawValue)]: \(error.explanation).\n".utf8)); exit(1)
        } catch {
            // Never print paths, input JSON, declared sidecars, or arbitrary errors.
            FileHandle.standardError.write(Data("Pacing analyzer failed [input.operationFailed]: Input could not be read or decoded.\n".utf8)); exit(1)
        }
    }
    private static func identity() throws -> Manifest {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { throw AnalyzerFailure.analyzerIdentity }
        let decoder = JSONDecoder()
        let expected = try decoder.decode(BuildMetadata.self, from: Data(PacingAnalyzerBuild.metadataJSON.utf8))
        let manifest: Manifest
        do {
            manifest = try decoder.decode(Manifest.self,
                from: readBounded(executable.deletingLastPathComponent().appendingPathComponent("analyzer.json"), limit: Limits.manifest))
        } catch { throw AnalyzerFailure.analyzerIdentity }
        guard manifest.metadata == expected, manifest.interface == "swiftlight.pacing-analyzer/1",
              manifest.executable == executable.lastPathComponent, lowerDigest(manifest.executable_sha256),
              manifest.max_input_bytes == Limits.input else {
            throw AnalyzerFailure.analyzerIdentity
        }
        guard digest(try readBounded(executable, limit: Limits.executable)) == manifest.executable_sha256 else { throw AnalyzerFailure.manifestHash }
        return manifest
    }
    private static func run() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let manifest = try identity()
        if arguments == ["--interface"] {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(manifest)); FileHandle.standardOutput.write(Data("\n".utf8))
            return
        }
        guard arguments.count == 5, arguments[3] == "--output", !arguments[4].isEmpty else { throw AnalyzerFailure.arguments }
        let output = URL(fileURLWithPath: arguments[4])
        var existing = stat()
        guard output.withUnsafeFileSystemRepresentation({ path in path.map { lstat($0, &existing) } ?? -1 }) != 0 else {
            throw AnalyzerFailure.outputExists
        }
        switch arguments[0] {
        case "format-capture":
            guard arguments[1] == "--input", !arguments[2].isEmpty else { throw AnalyzerFailure.arguments }
            let snapshot = try loadCapture(readBounded(URL(fileURLWithPath: arguments[2]), limit: Limits.input))
            _ = try evaluateCapture(snapshot)
            // The sharing payload is exactly the production scalar Snapshot.
            // Codable drops unknown fields at every nesting level. Its variable
            // string values are closed enums; sourceClock/localClock/scope are
            // compiled constants. Re-audit this boundary if that schema changes.
            try writeNew(snapshot, to: output)
        case "analyze":
            guard arguments[1] == "--input", !arguments[2].isEmpty else { throw AnalyzerFailure.arguments }
            let data = try readBounded(URL(fileURLWithPath: arguments[2]), limit: Limits.input)
            let snapshot = try loadCapture(data)
            let evaluation = try evaluateCapture(snapshot)
            let reasons = evaluation.reasons.map(\.rawValue) + ["campaignRequired"]
            try writeNew(AnalyzeReport(analyzer_interface: manifest.interface, executable_sha256: manifest.executable_sha256,
                reasons: reasons.sorted(), capture_sha256: digest(data), evaluation: evaluation), to: output)
        case "compare":
            guard arguments[1] == "--campaign", !arguments[2].isEmpty else { throw AnalyzerFailure.arguments }
            let campaignURL = URL(fileURLWithPath: arguments[2])
            let campaignData = try readBounded(campaignURL, limit: Limits.campaign)
            let campaign: Campaign
            do { campaign = try JSONDecoder().decode(Campaign.self, from: campaignData) }
            catch { throw AnalyzerFailure.campaign }
            try compare(campaign, relativeTo: campaignURL.deletingLastPathComponent(), manifest: manifest, output: output)
        default: throw AnalyzerFailure.arguments
        }
    }

    private static func compare(_ campaign: Campaign, relativeTo directory: URL, manifest: Manifest, output: URL) throws {
        guard campaign.interface == "swiftlight.pacing-campaign/1",
              campaign.trials.count <= Limits.trials else { throw AnalyzerFailure.campaign }
        var tuples = Set<String>(), reasons = Set<String>(), reports: [TrialReport] = []
        let identityFields: [(String, (Trial) -> String?, (String) -> Bool)] = [
            ("machineToken", { $0.machine_token }, token), ("displayToken", { $0.display_token }, token),
            ("conditionsSHA256", { $0.conditions_sha256 }, lowerDigest),
            ("appExecutableSHA256", { $0.app_executable_sha256 }, lowerDigest),
            ("appSourceSHA256", { $0.app_source_sha256 }, lowerDigest)
        ]
        var missing = false, mismatch = false, protocolMismatch = false
        if campaign.trials.isEmpty { missing = true; reasons.insert("trialsUnavailable") }
        for (name, field, valid) in identityFields {
            var known = Set<String>()
            for trial in campaign.trials {
                let value = field(trial)
                if unavailable(value) { missing = true; reasons.insert(name + "Unavailable") }
                else if let value, valid(value) { known.insert(value) }
                else { throw AnalyzerFailure.campaign }
            }
            if known.count > 1 { mismatch = true; reasons.insert(name + "Mismatch") }
        }
        for trial in campaign.trials {
            guard (1...3).contains(trial.repetition), !trial.capture_path.isEmpty, trial.capture_path.utf8.count <= 4_096,
                  !trial.capture_path.utf8.contains(0) else { throw AnalyzerFailure.campaign }
            guard tuples.insert(trial.mode.rawValue + ":" + String(trial.repetition)).inserted else { throw AnalyzerFailure.duplicateTrial }
            if !unavailable(trial.capture_sha256), !lowerDigest(trial.capture_sha256!) { throw AnalyzerFailure.campaign }
            let url = URL(fileURLWithPath: trial.capture_path, relativeTo: directory).standardizedFileURL
            let data = try readBounded(url, limit: Limits.input), actual = digest(data)
            if let declared = trial.capture_sha256, !unavailable(declared) {
                guard declared == actual else { throw AnalyzerFailure.captureHash }
            } else { missing = true; reasons.insert("captureSHA256Unavailable") }
            let snapshot = try loadCapture(data)
            guard snapshot.plan.mode == trial.mode else { throw AnalyzerFailure.modeMismatch }
            guard snapshot.plan.repetition == trial.repetition else { throw AnalyzerFailure.repetitionMismatch }
            guard snapshot.plan.displayCase == trial.display_case else { throw AnalyzerFailure.displayMismatch }
            let minimumEligible: Double = snapshot.plan.kind == .transition ? 120 : 300
            if snapshot.plan.warmupSeconds < 120 || snapshot.plan.requiredEligibleSeconds < minimumEligible ||
               snapshot.plan.evidenceKind != .liveAPIReported {
                protocolMismatch = true; reasons.insert("protocolMismatch")
            }
            reports.append(TrialReport(mode: trial.mode, repetition: trial.repetition, display_case: trial.display_case,
                                       capture_sha256: actual, evaluation: try evaluateCapture(snapshot)))
        }
        // Identity attestation is separate from recorded conditions. Only the
        // actual production comparison can interpret cohort/score/latency evidence.
        let production: PacingExperimentEvaluation?
        if missing || mismatch || protocolMismatch { production = nil }
        else { production = .compare(reports.map(\.evaluation), matchedConditionsVerified: campaign.matched_conditions_verified) }
        if let production { reasons.formUnion(production.reasons.map(\.rawValue)) }
        try writeNew(CompareReport(analyzer_interface: manifest.interface, executable_sha256: manifest.executable_sha256,
            disposition: production?.disposition ?? .defer,
            metadata_status: mismatch ? "mismatch" : missing ? "unavailable" : "matched",
            reasons: reasons.sorted(), production_comparison: production, trials: reports), to: output)
    }
}
