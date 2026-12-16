#ifndef MAV_FAKE_ENGINE_H
#define MAV_FAKE_ENGINE_H
/* TEST ONLY. The production decoder engine (decoder.cpp, parser and PyroWave
 * framing) compiled with a CoreVideo fake backend and every symbol renamed to
 * mavfake_*. Types are the real ABI 2 types from MoonlightAppleVideo. */
#include <moonlight_apple_video/decoder.h>
#ifdef __cplusplus
extern "C" {
#endif
mav_result mavfake_decoder_create(const mav_config *config, mav_decoder **decoder);
mav_result mavfake_decoder_submit_copy(mav_decoder *decoder, const mav_access_unit *unit);
mav_result mavfake_decoder_wait_for_capacity(mav_decoder *decoder, uint64_t timeout_ns);
mav_result mavfake_decoder_drain(mav_decoder *decoder);
mav_result mavfake_decoder_reset(mav_decoder *decoder);
mav_result mavfake_decoder_destroy(mav_decoder *decoder);
mav_result mavfake_decoder_get_metrics(mav_decoder *decoder, mav_metrics *metrics);
mav_result mavfake_completion_get_decode_trace(const mav_completion *completion, mav_decode_trace *out);
mav_result mavfake_completion_copy(const mav_completion *completion, mav_completion *out);
mav_result mavfake_query_capability(mav_codec codec, mav_capability *capability);
mav_result mavfake_query_profile_capability(mav_codec codec, uint32_t bit_depth, uint32_t chroma_format, mav_capability *capability);
void mavfake_gpu_frame_retain(mav_gpu_frame frame);
void mavfake_gpu_frame_release(mav_gpu_frame frame);
void *mavfake_gpu_frame_plane(mav_gpu_frame frame, uint32_t plane);
uint32_t mavfake_gpu_frame_chroma(mav_gpu_frame frame);

/* Fake backend controls. Global state: tests using it must run serially. */
enum { MAV_FAKE_INLINE = 0, MAV_FAKE_DELAYED = 1, MAV_FAKE_SYNC_FAILURE = 2,
       MAV_FAKE_ASYNC_FAILURE = 3, MAV_FAKE_DROP = 4,
       /* Inline output carrying the fake mav_gpu_frame instead of a pixel buffer. */
       MAV_FAKE_GPU = 5 };
void mav_fake_reset_state(void);
void mav_fake_set_mode(int mode);
/* Completes delayed work; concurrent != 0 uses one thread per work item. */
void mav_fake_finish(int concurrent);
/* Number of fake pixel buffers currently retained by the engine. */
long mav_fake_engine_retained(void);
/* While set, backend submit blocks (holding the engine's operation mutex)
 * until cleared, so concurrent controls observe WOULD_BLOCK. */
void mav_fake_hold_submit(int hold);
/* The fake gpu frame's three plane objects (borrowed; the test keeps them alive)
 * and chroma (1 or 3 valid; anything else exercises the lease's failure path). */
void mav_fake_set_gpu_frame(void *plane0, void *plane1, void *plane2, uint32_t chroma);
/* Gpu-frame hooks for a NativeEngine table, counting retains and releases. */
void mav_fake_gpu_retain(mav_gpu_frame frame);
void mav_fake_gpu_release(mav_gpu_frame frame);
void *mav_fake_gpu_plane(mav_gpu_frame frame, uint32_t plane);
uint32_t mav_fake_gpu_chroma(mav_gpu_frame frame);
long mav_fake_gpu_retains(void);
long mav_fake_gpu_releases(void);
int mav_fake_submits_holding(void);
#ifdef __cplusplus
}
#endif
#endif
