#pragma once
#include "StreamBridge.h"

// Benchmark-only module. These functions are not part of the production bridge.
typedef struct SFHandoffBenchmarkFixture SFHandoffBenchmarkFixture;
SFHandoffBenchmarkFixture *sf_handoff_benchmark_create(size_t payload_bytes,
    size_t fragment_bytes, bool pyrowave, unsigned loss_every);
void sf_handoff_benchmark_destroy(SFHandoffBenchmarkFixture *fixture);
// Overwrites both borrowed packet buffers and reusable C output buffers, allowing
// the retained Swift frame to be checked outside every measured interval.
void sf_handoff_benchmark_overwrite(SFHandoffBenchmarkFixture *fixture, uint8_t byte);
int sf_handoff_benchmark_invoke(SFHandoffBenchmarkFixture *fixture, bool swift_handoff,
    int (*video)(void *context, const SFVideoFrame *frame), void *context,
    unsigned *completions);
