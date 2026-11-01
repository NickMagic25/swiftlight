#include "handoff_benchmark.h"
#include <limits.h>
// Compile the exact production owner into this benchmark-only translation unit.
// The wrapper excludes the ordinary StreamBridge.c.o to avoid duplicate symbols.
#include "../../Sources/shared/CStreamBridge/StreamBridge.c"

struct SFHandoffBenchmarkFixture {
    SFStream stream;
    DECODE_UNIT unit;
    LENTRY *entries;
    size_t count;
};

void sf_handoff_benchmark_destroy(SFHandoffBenchmarkFixture *fixture) {
    if (!fixture) return;
    if (fixture->entries) {
        for (size_t i = 0; i < fixture->count; ++i) free(fixture->entries[i].data);
    }
    free(fixture->entries);
    free(fixture->stream.frame_buffer);
    free(fixture->stream.frame_fragments);
    pthread_mutex_destroy(&fixture->stream.telemetry_mutex);
    free(fixture);
}

SFHandoffBenchmarkFixture *sf_handoff_benchmark_create(size_t payload_bytes,
    size_t fragment_bytes, bool pyrowave, unsigned loss_every) {
    if (!payload_bytes || payload_bytes > MAX_COMPRESSED_FRAME || !fragment_bytes ||
        fragment_bytes > INT_MAX || (!pyrowave && loss_every)) return NULL;
    size_t count = (payload_bytes + fragment_bytes - 1) / fragment_bytes;
    if (count > MAX_FRAME_FRAGMENTS) return NULL;
    SFHandoffBenchmarkFixture *fixture = calloc(1, sizeof(*fixture));
    if (!fixture) return NULL;
    if (pthread_mutex_init(&fixture->stream.telemetry_mutex, NULL)) {
        free(fixture);
        return NULL;
    }
    fixture->count = count;
    fixture->entries = calloc(count, sizeof(*fixture->entries));
    fixture->stream.frame_buffer = malloc(payload_bytes);
    fixture->stream.frame_fragments = pyrowave ? calloc(count, sizeof(SFVideoFragment)) : NULL;
    if (!fixture->entries || !fixture->stream.frame_buffer ||
        (pyrowave && !fixture->stream.frame_fragments)) goto failed;
    for (size_t i = 0, offset = 0; i < count; ++i) {
        size_t length = payload_bytes - offset;
        if (length > fragment_bytes) length = fragment_bytes;
        char *bytes = malloc(length);
        if (!bytes) goto failed;
        for (size_t j = 0; j < length; ++j) bytes[j] = (char)(((offset + j) * 13 + 7) & 255);
        bool lost = loss_every && (i + 1) % loss_every == 0;
        fixture->entries[i] = (LENTRY) { .data = bytes, .length = (int)length,
            .bufferType = lost ? BUFFER_TYPE_LOST : pyrowave && i % 32 == 0 ?
                BUFFER_TYPE_RECORD_START : BUFFER_TYPE_PICDATA,
            .next = i + 1 < count ? &fixture->entries[i + 1] : NULL };
        offset += length;
    }
    fixture->unit = (DECODE_UNIT) { .fullLength = (int)payload_bytes,
        .bufferList = fixture->entries, .frameNumber = 42, .frameType = FRAME_TYPE_IDR,
        .receiveTimeUs = 100, .enqueueTimeUs = 200, .presentationTimeUs = 300,
        .rtpTimestamp = 400, .lastRequiredPacketReceiveTimeUs = loss_every ? 0 : 150,
        .fecReadyTimeUs = 175, .queueOfferTimeUs = 225, .frameHostProcessingLatency = 123,
        .transportPartial = loss_every != 0, .pyrowaveCriticalPackets = pyrowave ? 1 : 0,
        .hdrActive = true, .hdrMetadataValid = true,
        .hdrMetadata = { .maxDisplayLuminance = 1000, .maxContentLightLevel = 1200 } };
    atomic_store(&fixture->stream.negotiated_video_format,
        pyrowave ? VIDEO_FORMAT_PYROWAVE : VIDEO_FORMAT_H265);
    // Initialize the immutable common-c clock once, outside all measured calls.
    (void)PltGetMicroseconds();
    return fixture;
failed:
    sf_handoff_benchmark_destroy(fixture);
    return NULL;
}

void sf_handoff_benchmark_overwrite(SFHandoffBenchmarkFixture *fixture, uint8_t byte) {
    if (!fixture) return;
    for (size_t i = 0; i < fixture->count; ++i)
        memset(fixture->entries[i].data, byte, (size_t)fixture->entries[i].length);
    memset(fixture->stream.frame_buffer, byte, (size_t)fixture->unit.fullLength);
    if (fixture->stream.frame_fragments)
        memset(fixture->stream.frame_fragments, byte, fixture->count * sizeof(SFVideoFragment));
}

int sf_handoff_benchmark_invoke(SFHandoffBenchmarkFixture *fixture, bool swift_handoff,
    int (*video)(void *context, const SFVideoFrame *frame), void *context,
    unsigned *completions) {
    if (!fixture || !video || !completions) return DR_NEED_IDR;
    fixture->stream.configuration.swift_video_handoff = swift_handoff;
    fixture->stream.callbacks.video = video;
    fixture->stream.context = context;
    TestFrameContext completion = {0};
    int result = consume_frame(&fixture->stream, &completion, &fixture->unit, test_complete);
    *completions = completion.completions;
    fixture->stream.callbacks.video = NULL;
    fixture->stream.context = NULL;
    return result;
}
