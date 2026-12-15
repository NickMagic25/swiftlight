// TEST ONLY: a portable backend for the renamed production engine. Outputs are
// real (non-IOSurface) CoreVideo buffers so Swift ARC ownership is exercised;
// nothing is decoded and no GPU or VideoToolbox session is created.
#include "backend.hpp"
#include "MAVFakeEngine.h"
#include <CoreVideo/CoreVideo.h>
#include <atomic>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <vector>
namespace {
std::mutex mutex; std::condition_variable hold_changed;
std::vector<std::shared_ptr<mav::Work>> pending;
int mode = MAV_FAKE_INLINE; bool hold = false; int holding = 0;
std::atomic<long> references{0};
// A fake mav_gpu_frame: plane objects supplied by the test, no Metal device. The
// engine's own gpu-frame hooks are the no-op unavailable ones; the facade reaches
// these through its NativeEngine table, exactly as it reaches the real ones.
struct FakeGPUFrame { void* planes[3] = {}; uint32_t chroma = 0; };
FakeGPUFrame gpu_frame; std::atomic<long> gpu_retains{0}, gpu_releases{0};
// Completions running on finish() threads. Drain/invalidate join them first, as
// VideoToolbox's wait for asynchronous frames joins its output callbacks.
int in_flight = 0; std::condition_variable flight_changed;
void complete(const std::shared_ptr<mav::Work>& w, int m) {
    mav::BackendOutput o; o.callback_ns = mav_monotonic_time_ns(); o.width = 64; o.height = 64; o.pixel_format = 0x34323076;
    if (m == MAV_FAKE_SYNC_FAILURE || m == MAV_FAKE_ASYNC_FAILURE) { o.result = MAV_DECODER_FAILED; o.status = -99; }
    else if (m == MAV_FAKE_DROP) o.dropped = true;
    CVPixelBufferRef buffer = nullptr;
    if (o.result == MAV_OK && !o.dropped && w->display && m == MAV_FAKE_GPU) {
        o.gpu_frame = reinterpret_cast<mav_gpu_frame>(&gpu_frame);
    } else if (o.result == MAV_OK && !o.dropped && w->display) {
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nullptr, &buffer);
        o.image = buffer;
    }
    w->complete(o);
    if (buffer) CVPixelBufferRelease(buffer);   // the engine retained what it keeps
}
}
extern "C" {
void mav_fake_reset_state(void) {
    std::lock_guard<std::mutex> l(mutex); pending.clear(); mode = MAV_FAKE_INLINE; hold = false;
    gpu_frame = FakeGPUFrame{}; gpu_retains = 0; gpu_releases = 0;
}
void mav_fake_set_gpu_frame(void* plane0, void* plane1, void* plane2, uint32_t chroma) {
    std::lock_guard<std::mutex> l(mutex); gpu_frame.planes[0] = plane0; gpu_frame.planes[1] = plane1; gpu_frame.planes[2] = plane2;
    gpu_frame.chroma = chroma;
}
void mav_fake_gpu_retain(mav_gpu_frame f) { if (f) ++gpu_retains; }
void mav_fake_gpu_release(mav_gpu_frame f) { if (f) ++gpu_releases; }
void* mav_fake_gpu_plane(mav_gpu_frame f, uint32_t plane) {
    auto* frame = reinterpret_cast<FakeGPUFrame*>(f); return frame && plane < 3 ? frame->planes[plane] : nullptr;
}
uint32_t mav_fake_gpu_chroma(mav_gpu_frame f) { auto* frame = reinterpret_cast<FakeGPUFrame*>(f); return frame ? frame->chroma : 0; }
long mav_fake_gpu_retains(void) { return gpu_retains.load(); }
long mav_fake_gpu_releases(void) { return gpu_releases.load(); }
void mav_fake_set_mode(int m) { std::lock_guard<std::mutex> l(mutex); mode = m; }
long mav_fake_engine_retained(void) { return references.load(); }
void mav_fake_hold_submit(int h) { { std::lock_guard<std::mutex> l(mutex); hold = h != 0; } hold_changed.notify_all(); }
int mav_fake_submits_holding(void) { std::lock_guard<std::mutex> l(mutex); return holding; }
void mav_fake_finish(int concurrent) {
    std::vector<std::shared_ptr<mav::Work>> work; int m;
    { std::lock_guard<std::mutex> l(mutex); work.swap(pending); m = mode; }
    std::vector<std::thread> threads;
    auto run = [m](const std::shared_ptr<mav::Work>& w) {
        { std::lock_guard<std::mutex> l(mutex); ++in_flight; }
        complete(w, m);
        { std::lock_guard<std::mutex> l(mutex); --in_flight; } flight_changed.notify_all();
    };
    for (auto& w : work) { if (concurrent) threads.emplace_back([w, run] { run(w); }); else run(w); }
    for (auto& t : threads) t.join();
}
}
namespace mav {
class FakeBackend final : public Backend {
public:
    mav_result configure(const Format&, const mav_config&, const mav_color&) override { return MAV_OK; }
    void submit(std::shared_ptr<Work> w) override {
        int m;
        {
            std::unique_lock<std::mutex> l(mutex);
            if (hold) { ++holding; hold_changed.notify_all(); hold_changed.wait(l, [] { return !hold; }); --holding; }
            m = mode;
        }
        w->submit_ns.store(mav_monotonic_time_ns());
        if (m == MAV_FAKE_INLINE || m == MAV_FAKE_SYNC_FAILURE || m == MAV_FAKE_DROP || m == MAV_FAKE_GPU) complete(w, m);
        else { std::lock_guard<std::mutex> l(mutex); pending.push_back(w); }
        w->return_ns.store(mav_monotonic_time_ns());
    }
    static void join() { std::unique_lock<std::mutex> l(mutex); flight_changed.wait(l, [] { return in_flight == 0; }); }
    mav_result drain() override { join(); mav_fake_finish(0); return MAV_OK; }
    void invalidate() override { join(); mav_fake_finish(0); }
    BackendInfo info() const override { BackendInfo i; i.hardware = 1; i.pixel_format = 0x34323076; return i; }
};
std::unique_ptr<Backend> make_backend() { return std::make_unique<FakeBackend>(); }
mav_result backend_capability(mav_codec c, mav_capability& cap) { cap.codec = c; cap.api_available = 1; cap.hardware_decode_candidate = 1; return MAV_OK; }
mav_result backend_profile_capability(mav_codec c, uint32_t, uint32_t, mav_capability& cap) { cap.codec = c; cap.api_available = 1; cap.hardware_decode_candidate = 0; return MAV_UNSUPPORTED; }
void retain_pixel(mav_pixel_buffer p) { CVPixelBufferRetain(p); ++references; }
void release_pixel(mav_pixel_buffer p) { --references; CVPixelBufferRelease(p); }
}
