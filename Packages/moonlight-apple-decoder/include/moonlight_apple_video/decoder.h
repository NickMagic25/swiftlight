#ifndef MOONLIGHT_APPLE_VIDEO_DECODER_H
#define MOONLIGHT_APPLE_VIDEO_DECODER_H
#include <stddef.h>
#include <stdint.h>
#ifdef __APPLE__
#include <CoreVideo/CVPixelBuffer.h>
typedef CVPixelBufferRef mav_pixel_buffer;
#else
typedef struct __CVBuffer *mav_pixel_buffer;
#endif
#ifdef __cplusplus
extern "C" {
#endif
#define MAV_ABI_VERSION 2u
#define MAV_MAX_ACCESS_UNIT_BYTES (64u * 1024u * 1024u)
#define MAV_MAX_SPANS 4096u
typedef struct mav_decoder mav_decoder;
typedef struct mav_gpu_frame_opaque *mav_gpu_frame;
typedef enum mav_result {
    MAV_OK=0, MAV_WOULD_BLOCK=1, MAV_INVALID_ARGUMENT=2, MAV_MALFORMED_INPUT=3,
    MAV_UNSUPPORTED=4, MAV_NEED_RANDOM_ACCESS=5, MAV_DECODER_FAILED=6,
    MAV_OUT_OF_MEMORY=7, MAV_REENTRANT_CALL=8, MAV_CLOSED=9, MAV_TIMEOUT=10,
    MAV_API_UNAVAILABLE=11
} mav_result;
typedef enum mav_codec { MAV_CODEC_AV1=1, MAV_CODEC_HEVC=2, MAV_CODEC_PYROWAVE=3 } mav_codec;
typedef enum mav_framing { MAV_FRAMING_AV1_LOW_OVERHEAD=1, MAV_FRAMING_HEVC_ANNEX_B=2, MAV_FRAMING_PYROWAVE=3 } mav_framing;
typedef enum mav_hardware_policy { MAV_HARDWARE_REQUIRED=0, MAV_HARDWARE_PREFERRED=1 } mav_hardware_policy;
typedef enum mav_completion_status {
    MAV_COMPLETION_OUTPUT=0, MAV_COMPLETION_NO_DISPLAY=1, MAV_COMPLETION_FAILED=2,
    MAV_COMPLETION_DROPPED=3, MAV_COMPLETION_CANCELLED=4
} mav_completion_status;
typedef struct mav_time { int64_t value; int32_t timescale; uint32_t valid; } mav_time;
enum { MAV_COLOR_DESCRIPTION=1, MAV_COLOR_RANGE=2, MAV_COLOR_CHROMA_LOCATION=4,
       MAV_COLOR_MASTERING=8, MAV_COLOR_CONTENT_LIGHT=16 };
/* ISO/IEC 23091-2 color values. Mastering bytes use big endian HEVC/SMPTE2086
 * units (G,B,R,white xy /50000, max/min luminance /10000); content light is
 * big endian maxCLL/maxFALL. Chroma locations: 0 left, 1 center, 2 top-left,
 * 3 top, 4 bottom-left, 5 bottom (HEVC chroma_sample_loc_type values).
 * Unknown fields have their validity bit cleared. */
typedef struct mav_color {
    uint32_t valid; uint16_t primaries, transfer, matrix; uint8_t full_range;
    uint8_t chroma_location; uint8_t mastering[24]; uint8_t content_light[4];
} mav_color;
typedef struct mav_span { const uint8_t *data; size_t size; } mav_span;
enum { MAV_INPUT_RANDOM_ACCESS=1, MAV_INPUT_DISCONTINUITY=2 };
enum { MAV_PYROWAVE_FRAGMENT_DATA=0, MAV_PYROWAVE_FRAGMENT_LOST=1,
       MAV_PYROWAVE_FRAGMENT_RECORD_START=2 };
typedef struct mav_pyrowave_fragment { uint32_t offset, size, kind; } mav_pyrowave_fragment;
typedef struct mav_access_unit {
    uint32_t struct_size, version; mav_codec codec; mav_framing framing;
    const mav_span *spans; size_t span_count; uint64_t frame_id; void *caller_context;
    mav_time pts, dts, duration; uint32_t flags; mav_color color;
    /* Values in mav_monotonic_time_ns domain; zero means unavailable.
     * Do not put host presentation timestamps or unmapped common-c clock here. */
    uint64_t scheduled_arrival_ns, first_packet_ns;
    /* PyroWave packet payloads, after the transport's short frame header is
     * removed. If supplied, these ranges must tile all AU bytes in order.
     * Lost ranges contain placeholders and are never interpreted as records. */
    const mav_pyrowave_fragment *pyrowave_fragments;
    size_t pyrowave_fragment_count;
    uint32_t pyrowave_critical_packets;
} mav_access_unit;
enum { MAV_TRACE_PREPARATION=1, MAV_TRACE_VT_SUBMIT=2, MAV_TRACE_VT_RETURN=4,
       MAV_TRACE_CALLBACK=8, MAV_TRACE_ARRIVAL=16, MAV_TRACE_FIRST_PACKET=32 };
typedef struct mav_trace {
    uint32_t valid; uint64_t first_packet_ns, scheduled_arrival_ns, admission_ns;
    uint64_t preparation_start_ns, preparation_end_ns, vt_submit_ns, vt_return_ns;
    uint64_t callback_ns, handoff_ns;
    /* With multiple child samples: first submit to last callback, distinguished
     * by internal_samples. Existing-frame events are not newly decoded frames. */
} mav_trace;
enum { MAV_DECODE_TRACE_BACKEND_START=1, MAV_DECODE_TRACE_BACKEND_SUBMIT=2,
       MAV_DECODE_TRACE_BACKEND_RETURN=4, MAV_DECODE_TRACE_GPU_COMMIT=8,
       MAV_DECODE_TRACE_GPU_EXECUTION=16 };
/* Codec-neutral backend stages. CPU and mapped GPU timestamps share the
 * mav_monotonic_time_ns domain. Preparation/callback/handoff remain in mav_trace.
 * backend_start is entry to the backend; submit/return bracket its native decode
 * call (PyroWave CPU upload/Metal encoding, or VT DecodeFrame). gpu_commit is
 * immediately before Metal commit. GPU start/end are calibrated Metal host times,
 * read after completion; uncertainty is the half-width of the calibration bracket,
 * not physical timing accuracy. Unavailable/invalid stages have no validity bit.
 * With multiple child samples CPU stages span first entry/submit to last return;
 * internal_samples and show_existing_frame must distinguish those events. */
typedef struct mav_decode_trace {
    uint32_t struct_size, version, valid, reserved;
    uint64_t backend_start_ns, backend_submit_ns, backend_return_ns;
    uint64_t gpu_commit_ns, gpu_start_ns, gpu_end_ns, gpu_clock_uncertainty_ns;
} mav_decode_trace;
typedef struct mav_completion {
    uint32_t struct_size, version; uint64_t frame_id, generation; void *caller_context;
    mav_completion_status status; mav_result result; int32_t backend_status;
    mav_pixel_buffer pixel_buffer; mav_time pts, duration; mav_color color;
    uint32_t width, height, pixel_format, bit_depth, hardware_accelerated;
    uint32_t internal_samples, displayed_outputs, show_existing_frame;
    mav_trace trace;
    /* PyroWave GPU output, borrowed during the callback. Exactly one of
     * pixel_buffer and gpu_frame is present on an output completion. */
    mav_gpu_frame gpu_frame;
    /* Additive ABI-2 tail. Older callbacks retain the identical existing prefix.
     * Use mav_completion_get_decode_trace to read this optional size-tagged tail. */
    mav_decode_trace decode_trace;
} mav_completion;
/* Callback threads. A terminal completion runs on whichever thread finalizes
 * its submission: the thread inside mav_decoder_submit_copy (inline completion,
 * before submit returns), a backend/VideoToolbox/Metal completion thread, or the
 * thread calling mav_decoder_drain, mav_decoder_reset or mav_decoder_destroy
 * (resolved and cancelled work completes on the control caller's thread before
 * that control returns). Do not assume a callback thread or queue.
 * The capacity callback is a nonterminal hint delivered on the same thread
 * immediately after each terminal completion, still inside the callback scope;
 * the same REENTRANT_CALL rules apply to both callbacks. */
typedef void (*mav_completion_callback)(void *context, const mav_completion *completion);
typedef void (*mav_capacity_callback)(void *context);
typedef struct mav_config {
    uint32_t struct_size, version; mav_codec codec; uint32_t width, height, bit_depth;
    mav_hardware_policy hardware_policy; uint32_t max_frames_in_flight;
    /* CoreVideo FourCC constraints, zero count chooses 420v/f, x420/xf20,
     * 444v/f or x444/xf44 according to signaled depth, range and chroma.
     * Never silently narrows bit depth or downsamples chroma. */
    uint32_t pixel_formats[8], pixel_format_count;
    int32_t realtime; /* 0/1 */
    int32_t power_efficiency; /* -1 default, 0 disabled; 1 unsupported with realtime */
    uint32_t thread_count; /* 0 default, optional diagnostic hint */
    mav_color fallback_color;
    mav_completion_callback completion; mav_capacity_callback capacity_available; void *context;
    /* 0 infers chroma from the sequence header, 1 is 4:2:0, 3 is
     * 4:4:4. An explicit value must match the bitstream. PyroWave's floating point
     * bitstream has no bit-depth flag: bit_depth chooses R8/R16 UNORM output. */
    uint32_t chroma_format;
} mav_config;
typedef struct mav_metrics {
    uint32_t struct_size, version; uint64_t generation, accepted, completed, displayed;
    uint64_t no_display, failed, dropped, cancelled, would_block, rejected;
    uint64_t internal_samples, compressed_copy_count, compressed_copy_bytes;
    uint64_t outstanding, peak_outstanding, session_creations, recoveries;
    uint32_t hardware_accelerated, hardware_validated, pixel_format;
    int32_t realtime_status, power_efficiency_status, thread_count_status;
    int32_t realtime_effective, power_efficiency_effective, thread_count_effective;
    int32_t last_backend_status;
} mav_metrics;
typedef struct mav_capability {
    uint32_t struct_size, version; mav_codec codec;
    uint32_t api_available, hardware_decode_candidate;
    /* mav_query_capability returns a codec-level candidate. The profile query
     * validates a representative output; either still requires a successful
     * output and mav_metrics.hardware_validated for the actual stream. */
} mav_capability;
void mav_config_default(mav_config *config, mav_codec codec);
void mav_access_unit_default(mav_access_unit *unit, mav_codec codec);
uint64_t mav_monotonic_time_ns(void);
const char *mav_result_string(mav_result result);
mav_result mav_query_capability(mav_codec codec, mav_capability *capability);
/* HEVC/AV1 only, bit_depth 8/10 and chroma_format 1/3. Creates a short-lived,
 * hardware-required decoder and decodes one bounded representative access unit.
 * MAV_OK/candidate=1 requires actual hardware output with the exact canonical
 * pixel format and chroma-plane dimensions. Failure leaves candidate=0; no
 * result is cached, so temporary resource failures may be retried later.
 * Call off main and outside decoder callbacks. VideoToolbox drain/destroy can
 * block; this API does not promise a wall-clock timeout. */
mav_result mav_query_profile_capability(mav_codec codec, uint32_t bit_depth,
                                        uint32_t chroma_format, mav_capability *capability);
mav_result mav_decoder_create(const mav_config *config, mav_decoder **decoder);
/* One COMPLETE low-delay access unit. HEVC: Annex-B, any span boundaries.
 * AV1: low-overhead OBUs, each with an explicit LEB128 size field,
 * a single-layer temporal unit with at most one displayed image;
 * hidden coded frames and show_existing_frame are explicitly accounted for.
 * IVF, MP4 and AV1 Annex-B outer framing must be removed by an importer.
 * Accepted (MAV_OK) means bytes owned before return and exactly ONE terminal
 * completion, including configuration-only/no-display inputs. Synchronous
 * rejection (including WOULD_BLOCK) consumes nothing and yields no completion.
 * Random-access flags are hints; the parser validates actual codec syntax.
 * Config changes with pending work return WOULD_BLOCK; drain on a control
 * thread then retry. Input discontinuity requires reset first (flag alone
 * does not silently discard accepted work).
 *
 * Callbacks may be inline and on different threads. Buffers and completion
 * structs are BORROWED during callback; retain CVPixelBuffer or mav_gpu_frame
 * to keep output after callback/reset/destruction. No decoded CPU pixel planes
 * are copied by this core. PyroWave is an independent frame in either Vibepollo
 * record or length-prefixed framing. Invalid frames do not require keyframes.
 * User callbacks are never called holding the state mutex. Submit/control
 * operations must be serialized by the caller; concurrent operations return
 * WOULD_BLOCK. Queries and capacity wait may run concurrently. Callback may
 * query metrics, retain output and signal a worker, but must not submit, wait,
 * drain, reset or destroy (MAV_REENTRANT_CALL). Do not throw across this C ABI.
 * Do not block callbacks on another thread entering control operations.
 */
mav_result mav_decoder_submit_copy(mav_decoder *decoder, const mav_access_unit *unit);
/* Event-driven wait; 0 timeout polls, UINT64_MAX waits indefinitely.
 * A wake grants no reservation; retry submit. Not callable from callbacks. */
mav_result mav_decoder_wait_for_capacity(mav_decoder *decoder, uint64_t timeout_ns);
/* Drain completes accepted work, preserving config/reference state. Reset
 * discards old-generation output, cancels pending submissions, clears codec
 * state, and requires a new random-access point. On return no old callbacks
 * remain in progress. Retained CVPixelBuffers stay valid. Destruction closes
 * admission and synchronously resolves work. Caller must join other API users
 * before destroy. After destroy returns anything except WOULD_BLOCK or
 * REENTRANT_CALL, the handle is invalid even if backend drain reported failure. */
mav_result mav_decoder_drain(mav_decoder *decoder);
mav_result mav_decoder_reset(mav_decoder *decoder);
mav_result mav_decoder_destroy(mav_decoder *decoder);
mav_result mav_decoder_get_metrics(mav_decoder *decoder, mav_metrics *metrics);
/* Copies the optional codec-neutral stage trace. Initialize out.struct_size and
 * out.version. An older shorter ABI-2 completion returns MAV_API_UNAVAILABLE;
 * no tail is read and out is unchanged on failure. Safe during the callback. */
mav_result mav_completion_get_decode_trace(const mav_completion *completion, mav_decode_trace *out);
/* Bounded metadata copy for consumers compiled with an extended completion
 * header. Initialize out.struct_size/version. Copies the known source prefix and
 * zeroes an unavailable tail, without reading past source.struct_size. Preserves
 * the producer's size/version so optional getters still report unavailable.
 * Pixel/GPU pointers remain borrowed: this function does not retain outputs. */
mav_result mav_completion_copy(const mav_completion *completion, mav_completion *out);
/* The lease retains three immutable GPU planes independently of the decoder.
 * Textures cross the plain C ABI as borrowed id<MTLTexture> object pointers.
 * Keep the frame retained through renderer command completion. PyroWave decode
 * and render must use the textures' own Metal device. No CPU plane copies occur.
 * Chroma is 1 (4:2:0) or 3 (4:4:4). */
void mav_gpu_frame_retain(mav_gpu_frame frame);
void mav_gpu_frame_release(mav_gpu_frame frame);
void *mav_gpu_frame_plane(mav_gpu_frame frame, uint32_t plane);
uint32_t mav_gpu_frame_chroma(mav_gpu_frame frame);
#ifdef __cplusplus
}
#endif
#endif
