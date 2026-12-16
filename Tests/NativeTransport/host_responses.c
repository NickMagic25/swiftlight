#include "Limelight.h"
#include "Rtsp.h"
#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Test-only entry compiled from actual ControlStream.c by patch 0013. It accepts
// decoded V1 control bytes, then uses the actual parser, queue and dispatcher.
int LiHostControlCallbackSelfTest(const CONNECTION_LISTENER_CALLBACKS* callbacks,
    const unsigned char* const* packets, const int* lengths, int count);

static unsigned checks, rtsp_cases, control_runs;
#define CHECK(x) do { ++checks; if (!(x)) { \
    fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); \
} } while (0)

typedef struct {
    _Alignas(uint16_t) unsigned char bytes[4096];
    int length;
} Fixture;

// Hex is a lossless representation of the resource bytes, not an RTSP/control
// parser. It preserves CRLF headers and the hosts' distinct LF/CRLF SDP bodies.
static Fixture fixture(const char* root, const char* name) {
    char path[4096];
    CHECK(snprintf(path, sizeof(path), "%s/%s", root, name) < (int)sizeof(path));
    FILE* file = fopen(path, "rb");
    CHECK(file != NULL);
    Fixture result = {0};
    int high = -1, c;
    while ((c = fgetc(file)) != EOF) {
        if (isspace((unsigned char)c)) continue;
        CHECK(isxdigit((unsigned char)c));
        int digit = c <= '9' ? c - '0' : tolower((unsigned char)c) - 'a' + 10;
        if (high < 0) high = digit;
        else {
            CHECK(result.length < (int)sizeof(result.bytes));
            result.bytes[result.length++] = (unsigned char)((high << 4) | digit);
            high = -1;
        }
    }
    CHECK(!ferror(file) && high == -1);
    CHECK(fclose(file) == 0);
    return result;
}

static void option(RTSP_MESSAGE* message, const char* key, const char* expected) {
    const char* actual = getOptionContent(message->options, (char*)key);
    CHECK(actual != NULL && strcmp(actual, expected) == 0);
}

static void rtsp(const char* root) {
    static const struct {
        const char* file;
        int status, sequence;
        const char* reason;
        const char* payload;
    } cases[] = {
        { "sunshine-options", 200, 1, "OK", "" },
        { "vibepollo-describe", 200, 2, "OK", "v=0\ns=synthetic-vibepollo-fixture\nt=0 0\n" },
        { "shared-setup", 200, 3, "OK", "" },
        { "rubylight-options", 200, 4, "OK", "" },
        { "rubylight-describe", 200, 5, "OK", "v=0\r\ns=synthetic-rubylight-fixture\r\nt=0 0\r\n" },
        { "sunshine-refused", 403, 6, "Forbidden", "" },
        { "vibepollo-refused", 400, 7, "BAD REQUEST", "" },
        { "rubylight-refused", 405, 8, "Method Not Allowed", "" },
    };
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        char name[128];
        snprintf(name, sizeof(name), "rtsp/%s.rtsp.hex", cases[i].file);
        Fixture input = fixture(root, name);
        RTSP_MESSAGE message = {0};
        CHECK(parseRtspMessage(&message, (char*)input.bytes, input.length) == RTSP_ERROR_SUCCESS);
        // parseRtspMessage must own its parsed storage, not borrow the file buffer.
        memset(input.bytes, 0xA5, sizeof(input.bytes));
        CHECK(message.type == TYPE_RESPONSE && strcmp(message.protocol, "RTSP/1.0") == 0);
        CHECK(message.message.response.statusCode == cases[i].status);
        CHECK(strcmp(message.message.response.statusString, cases[i].reason) == 0);
        CHECK(message.sequenceNumber == cases[i].sequence);
        CHECK(message.payloadLength == (int)strlen(cases[i].payload));
        CHECK(message.payloadLength == 0 || memcmp(message.payload, cases[i].payload, message.payloadLength) == 0);
        if (i == 1 || i == 4) {
            char length[16];
            snprintf(length, sizeof(length), "%zu", strlen(cases[i].payload));
            option(&message, i == 1 ? "Content-length" : "Content-Length", length);
        }
        if (i == 2) {
            option(&message, "Session", "DEADBEEFCAFE;timeout = 90");
            option(&message, "Transport", "server_port=48101");
        }
        if (i == 3) option(&message, "Public", "OPTIONS, DESCRIBE, SETUP, ANNOUNCE, PLAY, TEARDOWN");
        if (i == 4) option(&message, "Content-Type", "application/sdp");
        // Actual serializer/parser ownership round trip; status refusal remains a
        // parsed status, not a claim that the handshake accepted this response.
        int length = 0;
        char* serialized = serializeRtspMessage(&message, &length);
        CHECK(serialized != NULL);
        RTSP_MESSAGE roundtrip = {0};
        CHECK(parseRtspMessage(&roundtrip, serialized, length) == RTSP_ERROR_SUCCESS);
        free(serialized);
        CHECK(roundtrip.sequenceNumber == message.sequenceNumber);
        CHECK(roundtrip.message.response.statusCode == cases[i].status);
        CHECK(roundtrip.payloadLength == message.payloadLength);
        CHECK(roundtrip.payloadLength == 0 || memcmp(roundtrip.payload, cases[i].payload, roundtrip.payloadLength) == 0);
        freeMessage(&roundtrip);
        freeMessage(&message);
        ++rtsp_cases;
    }
    // Malformed/incomplete RTSP parsing is deliberately not exercised here.
    // An initial author sanitizer stop is retained privately as an incomplete
    // validation leg; this ordinary runner makes no parser-safety claim.

}

enum { ORDINARY_RUMBLE = 1, TRIGGER_RUMBLE, ADAPTIVE };
typedef struct {
    unsigned kind;
    uint16_t controller, low, high;
    uint8_t flags, left_type, right_type, left[10], right[10];
} Delivery;
static Delivery deliveries[32];
static unsigned delivery_count;
static Delivery* next(unsigned kind, uint16_t controller) {
    CHECK(delivery_count < 32);
    Delivery* result = &deliveries[delivery_count++];
    *result = (Delivery){ .kind = kind, .controller = controller };
    return result;
}
static void rumble(uint16_t controller, uint16_t low, uint16_t high) {
    Delivery* result = next(ORDINARY_RUMBLE, controller);
    result->low = low; result->high = high;
}
static void trigger_rumble(uint16_t controller, uint16_t left, uint16_t right) {
    Delivery* result = next(TRIGGER_RUMBLE, controller);
    result->low = left; result->high = right;
}
static void adaptive(uint16_t controller, uint8_t flags, uint8_t left_type, uint8_t right_type,
                     uint8_t* left, uint8_t* right) {
    Delivery* result = next(ADAPTIVE, controller);
    result->flags = flags; result->left_type = left_type; result->right_type = right_type;
    memcpy(result->left, left, 10); memcpy(result->right, right, 10);
}
static int run(const Fixture* const* inputs, const int* lengths, int count) {
    const unsigned char* packets[8];
    CHECK(count <= 8);
    for (int i = 0; i < count; ++i) packets[i] = inputs[i]->bytes;
    CONNECTION_LISTENER_CALLBACKS listeners = {0};
    listeners.rumble = rumble; listeners.rumbleTriggers = trigger_rumble; listeners.setAdaptiveTriggers = adaptive;
    delivery_count = 0;
    ++control_runs;
    return LiHostControlCallbackSelfTest(&listeners, packets, lengths, count);
}
static Delivery one(const Fixture* input) {
    const Fixture* inputs[] = { input };
    CHECK(run(inputs, &input->length, 1) == 1 && delivery_count == 1);
    return deliveries[0];
}
static void motors(Delivery value, unsigned kind, uint16_t controller, uint16_t low, uint16_t high) {
    CHECK(value.kind == kind && value.controller == controller && value.low == low && value.high == high);
}
static void effects(Delivery value, uint8_t flags, uint8_t left_type, uint8_t right_type,
                    const uint8_t left[10], const uint8_t right[10]) {
    CHECK(value.kind == ADAPTIVE && value.controller == 2);
    CHECK(value.flags == flags && value.left_type == left_type && value.right_type == right_type);
    CHECK(memcmp(value.left, left, 10) == 0 && memcmp(value.right, right, 10) == 0);
}

static void control(const char* root) {
    Fixture on = fixture(root, "control/rumble-asymmetric.control.hex");
    Fixture zero = fixture(root, "control/rumble-zero.control.hex");
    Fixture trigger = fixture(root, "control/trigger-rumble-asymmetric.control.hex");
    Fixture trigger_zero = fixture(root, "control/trigger-rumble-zero.control.hex");
    Fixture both = fixture(root, "control/adaptive-both.control.hex");
    Fixture off = fixture(root, "control/adaptive-off.control.hex");
    Fixture unsupported = fixture(root, "control/adaptive-unsupported.control.hex");
    Fixture unselected = fixture(root, "control/adaptive-unselected.control.hex");
    static const uint8_t left[] = { 0x44, 0, 4, 0, 0, 0, 0, 0, 0, 0 };
    static const uint8_t right[] = { 0xF8, 3, 0, 0xFE, 0xFF, 0x3F, 0, 0, 0, 9 };
    static const uint8_t stopped[10] = {0};
    static const uint8_t simple_weapon[] = { 0x50, 0xA0, 0, 0, 0, 0, 0, 0, 0, 0 };
    static const uint8_t unknown[] = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    CHECK(on.length == 12 && trigger.length == 8 && both.length == 27 && off.length == 27);
    motors(one(&on), ORDINARY_RUMBLE, 2, 0x1234, 0xABCD);
    motors(one(&zero), ORDINARY_RUMBLE, 2, 0, 0);
    motors(one(&trigger), TRIGGER_RUMBLE, 3, 0x8000, 1);
    motors(one(&trigger_zero), TRIGGER_RUMBLE, 3, 0, 0);
    effects(one(&both), 0x0C, 0x25, 0x21, left, right);
    effects(one(&off), 0x0C, 0, 0, stopped, stopped);
    // Common-c preserves opaque effect modes/flags. Swift's later effect decoder
    // decides unsupported/malformed=>off and unselected=>no command separately.
    effects(one(&unsupported), 0x0C, 0x02, 0x7F, simple_weapon, unknown);
    effects(one(&unselected), 0x03, 0x25, 0x21, left, right);

    // Every strict prefix is incomplete. It must neither invoke a fabricated
    // zero-valued callback nor displace a complete queued state with the same key.
    const Fixture* complete[] = { &on, &trigger, &both };
    for (unsigned i = 0; i < 3; ++i) {
        const Fixture* input[] = { complete[i] };
        for (int length = 0; length < complete[i]->length; ++length) {
            CHECK(run(input, &length, 1) == 0 && delivery_count == 0);
        }
        const Fixture* valid_then_bad[] = { complete[i], complete[i] };
        int lengths[] = { complete[i]->length, complete[i]->length - 1 };
        CHECK(run(valid_then_bad, lengths, 2) == 1 && delivery_count == 1);
        if (i == 0) motors(deliveries[0], ORDINARY_RUMBLE, 2, 0x1234, 0xABCD);
        if (i == 1) motors(deliveries[0], TRIGGER_RUMBLE, 3, 0x8000, 1);
        if (i == 2) effects(deliveries[0], 0x0C, 0x25, 0x21, left, right);
        int reversed[] = { lengths[1], lengths[0] };
        CHECK(run(valid_then_bad, reversed, 2) == 1 && delivery_count == 1);
        if (i == 0) motors(deliveries[0], ORDINARY_RUMBLE, 2, 0x1234, 0xABCD);
        if (i == 1) motors(deliveries[0], TRIGGER_RUMBLE, 3, 0x8000, 1);
        if (i == 2) effects(deliveries[0], 0x0C, 0x25, 0x21, left, right);
    }
    const Fixture* latest[] = { &on, &zero, &both, &off };
    int latest_lengths[] = { on.length, zero.length, both.length, off.length };
    CHECK(run(latest, latest_lengths, 4) == 2 && delivery_count == 2);
    motors(deliveries[0], ORDINARY_RUMBLE, 2, 0, 0);
    effects(deliveries[1], 0x0C, 0, 0, stopped, stopped);

    // The queue must keep independent controllers and independently selected sides.
    Fixture other = on, left_only = both, right_only = both;
    // Ordinary rumble has a four-byte reserved marker after the V1 type;
    // controllerNumber therefore starts at byte six, unlike adaptive feedback.
    other.bytes[6] = 3;
    left_only.bytes[4] = 0x08; right_only.bytes[4] = 0x04;
    const Fixture* distinct[] = { &on, &other, &left_only, &right_only };
    int distinct_lengths[] = { on.length, other.length, left_only.length, right_only.length };
    CHECK(run(distinct, distinct_lengths, 4) == 4 && delivery_count == 4);
    motors(deliveries[0], ORDINARY_RUMBLE, 2, 0x1234, 0xABCD);
    motors(deliveries[1], ORDINARY_RUMBLE, 3, 0x1234, 0xABCD);
    effects(deliveries[2], 0x08, 0x25, 0x21, left, right);
    effects(deliveries[3], 0x04, 0x25, 0x21, left, right);
    const Fixture* none[] = { &on };
    CHECK(run(none, &on.length, 0) == 0 && delivery_count == 0);
    motors(one(&on), ORDINARY_RUMBLE, 2, 0x1234, 0xABCD);
}

int main(int argc, char** argv) {
    CHECK(argc == 2);
    rtsp(argv[1]);
    control(argv[1]);
    printf("{\"rtspCases\":%u,\"controlDrains\":%u,\"checks\":%u,\"result\":\"pass\"}\n",
           rtsp_cases, control_runs, checks);
    return 0;
}
