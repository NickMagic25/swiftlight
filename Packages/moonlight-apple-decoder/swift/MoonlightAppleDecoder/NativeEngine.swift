import MoonlightAppleVideo

/// The C ABI 2 entry points the facade calls. Production always uses `.production`,
/// the one native engine. Tests inject the same engine source built against a
/// portable fake backend; there is no second production implementation.
@available(macOS 14, iOS 17, tvOS 17, *)
struct NativeEngine: @unchecked Sendable {
    // Plain C function pointers: immutable and thread-safe to call per the C contract.
    var create: @convention(c) (UnsafePointer<mav_config>?, UnsafeMutablePointer<OpaquePointer?>?) -> mav_result
    var submit: @convention(c) (OpaquePointer?, UnsafePointer<mav_access_unit>?) -> mav_result
    var waitForCapacity: @convention(c) (OpaquePointer?, UInt64) -> mav_result
    var drain: @convention(c) (OpaquePointer?) -> mav_result
    var reset: @convention(c) (OpaquePointer?) -> mav_result
    var destroy: @convention(c) (OpaquePointer?) -> mav_result
    var metrics: @convention(c) (OpaquePointer?, UnsafeMutablePointer<mav_metrics>?) -> mav_result
    var completionCopy: @convention(c) (UnsafePointer<mav_completion>?, UnsafeMutablePointer<mav_completion>?) -> mav_result
    var decodeTrace: @convention(c) (UnsafePointer<mav_completion>?, UnsafeMutablePointer<mav_decode_trace>?) -> mav_result
    var capability: @convention(c) (mav_codec, UnsafeMutablePointer<mav_capability>?) -> mav_result
    var profileCapability: @convention(c) (mav_codec, UInt32, UInt32, UnsafeMutablePointer<mav_capability>?) -> mav_result
    var gpuRetain: @convention(c) (mav_gpu_frame?) -> Void
    var gpuRelease: @convention(c) (mav_gpu_frame?) -> Void
    var gpuPlane: @convention(c) (mav_gpu_frame?, UInt32) -> UnsafeMutableRawPointer?
    var gpuChroma: @convention(c) (mav_gpu_frame?) -> UInt32

    static let production = NativeEngine(
        create: mav_decoder_create, submit: mav_decoder_submit_copy, waitForCapacity: mav_decoder_wait_for_capacity,
        drain: mav_decoder_drain, reset: mav_decoder_reset, destroy: mav_decoder_destroy, metrics: mav_decoder_get_metrics,
        completionCopy: mav_completion_copy, decodeTrace: mav_completion_get_decode_trace,
        capability: mav_query_capability, profileCapability: mav_query_profile_capability,
        gpuRetain: mav_gpu_frame_retain, gpuRelease: mav_gpu_frame_release,
        gpuPlane: mav_gpu_frame_plane, gpuChroma: mav_gpu_frame_chroma)
}
