import Foundation
import MoonlightAppleDecoder

// Ownership smoke for the Swift facade (no hardware decode claimed): create,
// control, close, typed errors and capability queries over the one C engine.
@available(macOS 14, iOS 17, tvOS 17, *)
func runSmoke() throws {
    var configuration = DecoderConfiguration(codec: .hevc)
    configuration.chromaFormat = .yuv444
    let decoder = try VideoDecoder(configuration, onCompletion: { completion in
        // A real consumer moves completion.frame (already retained) into its own queue.
        _ = completion.frame?.storage
    })
    try decoder.drain()
    try decoder.reset()
    precondition(decoder.metrics()?.accepted == 0)
    do throws(DecoderError) { _ = try decoder.submit(AccessUnit(spans: [], frameID: 1)); preconditionFailure("empty unit accepted") }
    catch { precondition(error.code == .invalidArgument) }
    try decoder.close()
    do throws(DecoderError) { try decoder.close(); preconditionFailure("second close succeeded") }
    catch { precondition(error.code == .closed) }
    do throws(DecoderError) {
        _ = try VideoDecoder.profileCapability(ProfileQuery(codec: .hevc, bitDepth: 12, chromaFormat: .yuv444))
        preconditionFailure("12-bit profile accepted")
    } catch { precondition(error.code == .invalidArgument) }
    print("PASS: Swift facade lifecycle and typed errors (no hardware decode claimed)")
}

if #available(macOS 14, iOS 17, tvOS 17, *) {
    try runSmoke()
} else {
    print("SKIP: MoonlightAppleDecoder requires macOS 14 / iOS 17 / tvOS 17")
}
