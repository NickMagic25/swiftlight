#include "StreamBridge.h"
#include "Limelight-internal.h"
#include <stdlib.h>
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "CHECK failed %s:%d: %s\n", __FILE__, __LINE__, #condition); abort(); } } while (0)
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>

// Route-selection diagnostics through the real LiStartConnection resolution stage and
// resolveHostName loop. Only resolution and its TCP test are substituted; any address
// the stage keeps is loopback, so later real stages fail locally without traffic.
#include <errno.h>
#include <stdatomic.h>
#include <net/if.h>
#include <netdb.h>
#include <unistd.h>
enum { FAKE_ACCEPT, FAKE_REFUSE, FAKE_TIMEOUT, FAKE_UNREACHABLE, FAKE_HOLD_THEN_REFUSE };
// FAKE_HOLD_THEN_REFUSE parks the start thread inside its candidate test until released.
static pthread_mutex_t fake_hold_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t fake_hold_cond = PTHREAD_COND_INITIALIZER;
static bool fake_held, fake_released;
typedef struct { const char *text; const char *scope; int outcome; } FakeCandidate;
static const FakeCandidate *fake_candidates;
static int fake_candidate_count, fake_resolver_error, fake_resolutions, fake_live_lists;
static unsigned short fake_ports[16]; static int fake_port_count;
static int fake_connect_order[16]; // fake_candidates index of each TCP test, in test order
static uint8_t route_test_policy; // SF_ROUTE_POLICY_* used by the route start helpers
static bool fake_parse(const FakeCandidate *c, struct sockaddr_storage *out, socklen_t *length) {
    memset(out, 0, sizeof(*out));
    struct sockaddr_in *v4 = (struct sockaddr_in *)out; struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)out;
    if (inet_pton(AF_INET, c->text, &v4->sin_addr) == 1) { v4->sin_family = AF_INET; v4->sin_len = sizeof(*v4); *length = sizeof(*v4); return true; }
    if (inet_pton(AF_INET6, c->text, &v6->sin6_addr) == 1) {
        v6->sin6_family = AF_INET6; v6->sin6_len = sizeof(*v6); *length = sizeof(*v6);
        // "#n" is a literal interface index, which need not exist on this machine.
        v6->sin6_scope_id = !c->scope ? 0 : c->scope[0] == '#' ? (uint32_t)strtoul(c->scope + 1, NULL, 10) : if_nametoindex(c->scope);
        return true;
    }
    return false;
}
static int fake_getaddrinfo(const char *host, const char *service, const struct addrinfo *hints, struct addrinfo **result) {
    (void)host; CHECK(service == NULL); CHECK(hints->ai_flags == AI_ADDRCONFIG && hints->ai_socktype == SOCK_STREAM);
    ++fake_resolutions; *result = NULL;
    if (fake_resolver_error) return fake_resolver_error;
    struct addrinfo **tail = result;
    for (int i = 0; i < fake_candidate_count; ++i) {
        struct sockaddr_storage address; socklen_t length;
        CHECK(fake_parse(&fake_candidates[i], &address, &length));
        if (hints->ai_family != AF_UNSPEC && hints->ai_family != address.ss_family) continue;
        struct addrinfo *node = calloc(1, sizeof(*node)); CHECK(node);
        node->ai_family = address.ss_family; node->ai_socktype = SOCK_STREAM; node->ai_protocol = IPPROTO_TCP;
        node->ai_addrlen = length; node->ai_addr = malloc(sizeof(address)); CHECK(node->ai_addr);
        memcpy(node->ai_addr, &address, sizeof(address));
        *tail = node; tail = &node->ai_next;
    }
    if (*result) ++fake_live_lists;
    return 0;
}
static void fake_freeaddrinfo(struct addrinfo *list) {
    if (list) --fake_live_lists;
    while (list) { struct addrinfo *next = list->ai_next; free(list->ai_addr); free(list); list = next; }
}
static int fake_connect(const struct sockaddr_storage *address, unsigned short port) {
    int slot = fake_port_count < 16 ? fake_port_count++ : -1;
    if (slot >= 0) { fake_ports[slot] = port; fake_connect_order[slot] = -1; }
    for (int i = 0; i < fake_candidate_count; ++i) {
        struct sockaddr_storage candidate; socklen_t length; CHECK(fake_parse(&fake_candidates[i], &candidate, &length));
        if (candidate.ss_family != address->ss_family || memcmp(&candidate, address, length) != 0) continue;
        if (slot >= 0) fake_connect_order[slot] = i;
        switch (fake_candidates[i].outcome) {
        case FAKE_HOLD_THEN_REFUSE:
            pthread_mutex_lock(&fake_hold_mutex);
            fake_held = true; pthread_cond_broadcast(&fake_hold_cond);
            while (!fake_released) pthread_cond_wait(&fake_hold_cond, &fake_hold_mutex);
            pthread_mutex_unlock(&fake_hold_mutex);
            errno = ECONNREFUSED; return -1;
        case FAKE_ACCEPT: return socket(AF_INET, SOCK_DGRAM, 0);
        case FAKE_REFUSE: errno = ECONNREFUSED; return -1;
        case FAKE_TIMEOUT: errno = ETIMEDOUT; return -1;
        default: errno = EHOSTUNREACH; return -1;
        }
    }
    CHECK(!"fake connect to an unlisted address");
    return -1;
}
typedef struct { SFStream *stream; _Atomic bool done; _Atomic unsigned reads; } RouteReader;
static void *route_reader(void *context) {
    RouteReader *r = context;
    while (!atomic_load(&r->done)) {
        SFRouteDiagnostics d;
        int state = sf_stream_route_diagnostics(r->stream, &d);
        CHECK(state >= SF_ROUTE_STATE_NONE && state <= SF_ROUTE_STATE_CAPTURED);
        if (state == SF_ROUTE_STATE_CAPTURED) CHECK(d.passes_recorded <= SF_ROUTE_MAX_PASSES);
        else CHECK(d.passes_recorded == 0 && !d.selected_available); // nothing partial leaks out
        ++r->reads; sched_yield();
    }
    return NULL;
}
static uint32_t route_codec_support = 0x100;
static int route_failed_stage = -1;
static SFStream *route_event_stream;
static bool route_event_available;
static SFRouteDiagnostics route_event_record;
// The app may finalize its report from this failure event, before start returns.
static void route_event(void *context, int kind, int a, int b, int c, const char *message) {
    (void)context; (void)b; (void)c; (void)message;
    if (kind != SF_FAILED || route_failed_stage >= 0) return;
    route_failed_stage = a;
    route_event_available = sf_stream_route_diagnostics(route_event_stream, &route_event_record) == SF_ROUTE_STATE_CAPTURED;
}
static SFRouteDiagnostics run_route_start(const char *address, const char *rtsp_url, bool enabled,
        const FakeCandidate *candidates, int count, int resolver_error, bool *available, bool concurrent_reader) {
    fake_candidates = candidates; fake_candidate_count = count; fake_resolver_error = resolver_error;
    fake_resolutions = 0; fake_port_count = 0; route_failed_stage = -1;
    SFStreamConfiguration config = { .address = address, .app_version = "7.1.431.0", .rtsp_url = rtsp_url,
        .server_codec_support = route_codec_support,
        .video_formats = 0x100, .width = 1920, .height = 1080, .fps = 60, .bitrate_kbps = 20000,
        .has_permissions = true, .permissions = 0, .audio_channels = 2, .route_diagnostics = enabled,
        .route_policy = route_test_policy };
    SFStream *stream = sf_stream_create(&config, (SFStreamCallbacks){ .event = route_event }, NULL); CHECK(stream);
    route_event_stream = stream; route_event_available = false; memset(&route_event_record, 0, sizeof(route_event_record));
    SFRouteDiagnostics before; CHECK(sf_stream_route_diagnostics(stream, &before) == SF_ROUTE_STATE_NONE); // nothing before a start
    RouteReader reader = { .stream = stream }; pthread_t thread;
    if (concurrent_reader) {
        CHECK(!pthread_create(&thread, NULL, route_reader, &reader));
        while (atomic_load(&reader.reads) == 0) sched_yield(); // reads overlap the start
    }
    CHECK(sf_stream_start(stream) != 0); // never streams: resolution fails, or loopback RTSP is refused
    if (concurrent_reader) { atomic_store(&reader.done, true); pthread_join(thread, NULL); CHECK(reader.reads > 0); }
    CHECK(fake_live_lists == 0); // every resolver list was released
    SFRouteDiagnostics d; *available = sf_stream_route_diagnostics(stream, &d) == SF_ROUTE_STATE_CAPTURED;
    sf_stream_destroy(stream);
    return d;
}
static bool all_zero(const void *value, size_t size) {
    const unsigned char *bytes = value;
    for (size_t i = 0; i < size; ++i) if (bytes[i]) return false;
    return true;
}
static void *route_start_thread(void *stream) { return (void *)(intptr_t)sf_stream_start(stream); }
// Holds a real start inside its first candidate test, reads the record as the app's
// teardown would (optionally cancelling first), then lets the start finish late.
static int run_held_route_start(bool enabled, bool cancel, int *held_state, SFRouteDiagnostics *held,
        SFRouteDiagnostics *final_record, int *final_state) {
    static const FakeCandidate candidates[] = { { "fe80::9", "lo0", FAKE_HOLD_THEN_REFUSE }, { "127.0.0.1", NULL, FAKE_ACCEPT } };
    fake_candidates = candidates; fake_candidate_count = 2; fake_resolver_error = 0;
    fake_resolutions = 0; fake_port_count = 0; route_failed_stage = -1;
    fake_held = false; fake_released = false;
    SFStreamConfiguration config = { .address = "held-sentinel.local", .app_version = "7.1.431.0",
        .server_codec_support = 0x100, .video_formats = 0x100, .width = 1920, .height = 1080, .fps = 60,
        .bitrate_kbps = 20000, .has_permissions = true, .audio_channels = 2, .route_diagnostics = enabled,
        .route_policy = route_test_policy };
    SFStream *stream = sf_stream_create(&config, (SFStreamCallbacks){ .event = route_event }, NULL); CHECK(stream);
    route_event_stream = stream; route_event_available = false;
    SFRouteDiagnostics scratch; CHECK(sf_stream_route_diagnostics(stream, &scratch) == SF_ROUTE_STATE_NONE);
    pthread_t thread; CHECK(!pthread_create(&thread, NULL, route_start_thread, stream));
    pthread_mutex_lock(&fake_hold_mutex);
    struct timespec deadline; clock_gettime(CLOCK_REALTIME, &deadline); deadline.tv_sec += 20;
    while (!fake_held) CHECK(pthread_cond_timedwait(&fake_hold_cond, &fake_hold_mutex, &deadline) != ETIMEDOUT);
    pthread_mutex_unlock(&fake_hold_mutex);
    // The app's teardown finalizes its report before cancelling the start.
    *held_state = sf_stream_route_diagnostics(stream, held);
    if (cancel) {
        sf_stream_cancel_start(stream);
        CHECK(sf_stream_route_diagnostics(stream, &scratch) == *held_state); // cancel alone captures nothing
    }
    pthread_mutex_lock(&fake_hold_mutex); fake_released = true; pthread_cond_broadcast(&fake_hold_cond); pthread_mutex_unlock(&fake_hold_mutex);
    void *result; CHECK(!pthread_join(thread, &result));
    CHECK(fake_live_lists == 0);
    *final_state = sf_stream_route_diagnostics(stream, final_record);
    sf_stream_destroy(stream);
    return (int)(intptr_t)result;
}
static void validate_route_pending_and_scope(unsigned loopback) {
    int held_state, final_state; SFRouteDiagnostics held, final_record;

    // An opted-in start held mid-test is in progress, distinct from never started, with no
    // partial record exposed. Its later completion lands in the stream, not in the snapshot.
    CHECK(run_held_route_start(true, false, &held_state, &held, &final_record, &final_state) != 0);
    CHECK(held_state == SF_ROUTE_STATE_IN_PROGRESS && all_zero(&held, sizeof(held)));
    CHECK(final_state == SF_ROUTE_STATE_CAPTURED && final_record.stage == LI_ROUTE_STAGE_SELECTED);
    CHECK(final_record.input_kind == LI_ROUTE_INPUT_MDNS_NAME && final_record.pass_total == 1);
    SFRoutePass p = final_record.passes[0];
    CHECK(p.candidate_total == 2 && p.selected_position == 2 && p.result == LI_ROUTE_PASS_SELECTED);
    CHECK(p.candidates[0].outcome == LI_ROUTE_OUTCOME_REJECTED && p.candidates[0].interface_class == SF_ROUTE_INTERFACE_LOOPBACK);
    CHECK(p.candidates[1].outcome == LI_ROUTE_OUTCOME_ACCEPTED && final_record.selected.kind == LI_ROUTE_KIND_IPV4_LOOPBACK);
    CHECK(route_failed_stage > STAGE_NAME_RESOLUTION && route_event_available); // the later failure still carries it
    CHECK(held_state == SF_ROUTE_STATE_IN_PROGRESS && all_zero(&held, sizeof(held))); // snapshot unchanged

    // Cancel during the held test: the snapshot taken before cancelStart stays in progress;
    // the interrupted start completes late and its own record is still honest.
    int cancelled = run_held_route_start(true, true, &held_state, &held, &final_record, &final_state);
    CHECK(cancelled != 0);
    CHECK(held_state == SF_ROUTE_STATE_IN_PROGRESS && all_zero(&held, sizeof(held)));
    CHECK(final_state == SF_ROUTE_STATE_CAPTURED && final_record.input_kind == LI_ROUTE_INPUT_MDNS_NAME);
    CHECK(final_record.pass_total >= 1 && final_record.passes[0].candidates[0].outcome == LI_ROUTE_OUTCOME_REJECTED);
    CHECK(final_record.stage != LI_ROUTE_STAGE_NOT_REACHED);

    // Opt-out reports nothing, during or after the same held start.
    CHECK(run_held_route_start(false, false, &held_state, &held, &final_record, &final_state) != 0);
    CHECK(held_state == SF_ROUTE_STATE_NONE && final_state == SF_ROUTE_STATE_NONE);
    CHECK(all_zero(&held, sizeof(held)) && all_zero(&final_record, sizeof(final_record)));

    // Resolver scope: only a canonical sin6_scope_id names an interface. An unscoped link-local
    // address whose second group equals a real interface index stays unscoped.
    char noncanonical[32]; snprintf(noncanonical, sizeof(noncanonical), "fe80:%x::5", loopback);
    const FakeCandidate scoped[] = { { noncanonical, NULL, FAKE_REFUSE }, { "fe80::5", "lo0", FAKE_REFUSE },
        { "127.0.0.1", NULL, FAKE_ACCEPT } };
    bool available;
    SFRouteDiagnostics d = run_route_start("scope-sentinel.local", NULL, true, scoped, 3, 0, &available, false);
    CHECK(available && d.passes[0].candidates[0].kind == LI_ROUTE_KIND_IPV6_LINK_LOCAL);
    CHECK(d.passes[0].candidates[0].interface_class == SF_ROUTE_INTERFACE_UNSCOPED);
    CHECK(d.passes[0].candidates[1].interface_class == SF_ROUTE_INTERFACE_LOOPBACK);
}
// Wired-first policy through the production path: common-c's grouping and existing TCP
// tests, the bridge's egress derivation (scope, or the UDP-connect source address matched
// to an interface) and selection. Only the index -> interface-type lookup is substituted.
enum { FAKE_WIRED_INDEX = 32001, FAKE_WIFI_INDEX = 32002, FAKE_GONE_INDEX = 32003 };
static unsigned route_loopback_index; static uint8_t route_loopback_class;
static uint8_t fake_interface_class(uint32_t index) {
    if (index == route_loopback_index) return route_loopback_class;
    if (index == FAKE_WIRED_INDEX) return SF_ROUTE_INTERFACE_WIRED;
    if (index == FAKE_WIFI_INDEX) return SF_ROUTE_INTERFACE_WIFI;
    if (index == FAKE_GONE_INDEX) return SF_ROUTE_INTERFACE_UNKNOWN; // vanished: no name
    return SF_ROUTE_INTERFACE_OTHER; // every real interface here, so presence is controlled
}
static void validate_route_wired_first(unsigned loopback) {
    bool available;
    route_loopback_index = loopback;
    sf_route_self_test_set_interface_classifier(fake_interface_class);

    // Wi-Fi first in resolver order, a reachable wired route second.
    route_loopback_class = SF_ROUTE_INTERFACE_WIRED;
    const FakeCandidate both[] = { { "fe80::a", "#32002", FAKE_ACCEPT }, { "127.0.0.1", NULL, FAKE_ACCEPT } };
    route_test_policy = SF_ROUTE_POLICY_SYSTEM_ORDER; // default: unchanged resolver order
    SFRouteDiagnostics d = run_route_start("wired-sentinel.local", NULL, true, both, 2, 0, &available, false);
    CHECK(available && fake_port_count == 1 && fake_connect_order[0] == 0);
    CHECK(d.passes[0].policy == SF_ROUTE_POLICY_SYSTEM_ORDER && d.passes[0].selected_position == 1);
    CHECK(d.passes[0].candidates[0].egress == SF_ROUTE_EGRESS_NOT_EVALUATED && d.passes[0].candidates[0].test_order == 1);
    CHECK(d.passes[0].candidates[1].outcome == LI_ROUTE_OUTCOME_NOT_REACHED && d.passes[0].candidates[1].test_order == 0);
    CHECK(d.selected.kind == LI_ROUTE_KIND_IPV6_LINK_LOCAL && d.selected.interface_class == SF_ROUTE_INTERFACE_WIFI);
    CHECK(d.stage == LI_ROUTE_STAGE_LOCAL_ADDRESS_FAILED); // the fake Wi-Fi scope has no local address here
    CHECK(d.wired_interface == SF_ROUTE_WIRED_PRESENT);

    route_test_policy = SF_ROUTE_POLICY_WIRED_FIRST;
    d = run_route_start("wired-sentinel.local", NULL, true, both, 2, 0, &available, false);
    CHECK(available && fake_port_count == 1 && fake_connect_order[0] == 1); // the wired candidate is tested first
    SFRoutePass p = d.passes[0];
    CHECK(p.policy == SF_ROUTE_POLICY_WIRED_FIRST && p.result == LI_ROUTE_PASS_SELECTED && p.selected_position == 2);
    CHECK(p.candidates[0].egress == SF_ROUTE_EGRESS_OTHER && p.candidates[0].outcome == LI_ROUTE_OUTCOME_NOT_REACHED);
    CHECK(p.candidates[0].test_order == 0);
    CHECK(p.candidates[1].egress == SF_ROUTE_EGRESS_WIRED && p.candidates[1].outcome == LI_ROUTE_OUTCOME_ACCEPTED);
    CHECK(p.candidates[1].test_order == 1);
    CHECK(d.selected_available && d.selected.kind == LI_ROUTE_KIND_IPV4_LOOPBACK && d.selected.egress == SF_ROUTE_EGRESS_WIRED);
    CHECK(d.selected.test_order == 1 && d.stage == LI_ROUTE_STAGE_SELECTED && d.wired_interface == SF_ROUTE_WIRED_PRESENT);
    CHECK(route_failed_stage > STAGE_NAME_RESOLUTION); // later real stages ran against the kept address

    // Wired present but unreachable: tested first, rejected, then Wi-Fi is kept.
    const FakeCandidate wired_down[] = { { "fe80::a", "#32002", FAKE_ACCEPT }, { "127.0.0.1", NULL, FAKE_REFUSE } };
    d = run_route_start("wired-sentinel.local", NULL, true, wired_down, 2, 0, &available, false);
    CHECK(available && fake_port_count == 2 && fake_connect_order[0] == 1 && fake_connect_order[1] == 0);
    p = d.passes[0];
    CHECK(p.candidates[1].egress == SF_ROUTE_EGRESS_WIRED && p.candidates[1].outcome == LI_ROUTE_OUTCOME_REJECTED && p.candidates[1].test_order == 1);
    CHECK(p.candidates[0].outcome == LI_ROUTE_OUTCOME_ACCEPTED && p.candidates[0].test_order == 2 && p.selected_position == 1);
    CHECK(d.selected.egress == SF_ROUTE_EGRESS_OTHER && d.selected.interface_class == SF_ROUTE_INTERFACE_WIFI);

    // A wired candidate that times out also falls back, after the existing test.
    const FakeCandidate wired_silent[] = { { "fe80::b", "#32001", FAKE_TIMEOUT }, { "127.0.0.1", NULL, FAKE_ACCEPT } };
    route_loopback_class = SF_ROUTE_INTERFACE_WIFI;
    d = run_route_start("wired-sentinel.local", NULL, true, wired_silent, 2, 0, &available, false);
    CHECK(available && fake_connect_order[0] == 0 && d.passes[0].candidates[0].outcome == LI_ROUTE_OUTCOME_TIMED_OUT);
    CHECK(d.passes[0].candidates[0].egress == SF_ROUTE_EGRESS_WIRED && d.selected.kind == LI_ROUTE_KIND_IPV4_LOOPBACK);
    CHECK(d.selected.egress == SF_ROUTE_EGRESS_OTHER && d.stage == LI_ROUTE_STAGE_SELECTED);

    // No wired interface at all: identical to resolver order, and recorded as absent.
    const FakeCandidate wifi_only[] = { { "fe80::a", "#32002", FAKE_ACCEPT }, { "127.0.0.1", NULL, FAKE_ACCEPT } };
    d = run_route_start("wired-sentinel.local", NULL, true, wifi_only, 2, 0, &available, false);
    CHECK(available && fake_connect_order[0] == 0 && d.passes[0].selected_position == 1);
    CHECK(d.wired_interface == SF_ROUTE_WIRED_ABSENT && d.selected.egress == SF_ROUTE_EGRESS_OTHER);
    CHECK(d.passes[0].candidates[1].egress == SF_ROUTE_EGRESS_OTHER && d.passes[0].candidates[1].outcome == LI_ROUTE_OUTCOME_NOT_REACHED);

    // A vanished interface and an unroutable or unclassified source are never preferred.
    const FakeCandidate unknown[] = { { "fe80::d", "#32003", FAKE_ACCEPT }, { "fe80::a", "#32002", FAKE_ACCEPT },
        { "2001:db8::7", NULL, FAKE_ACCEPT } };
    d = run_route_start("wired-sentinel.local", NULL, true, unknown, 3, 0, &available, false);
    CHECK(available && fake_connect_order[0] == 0 && d.passes[0].selected_position == 1);
    CHECK(d.passes[0].candidates[0].egress == SF_ROUTE_EGRESS_UNKNOWN);
    CHECK(d.passes[0].candidates[2].egress != SF_ROUTE_EGRESS_WIRED); // other or unknown, by this machine's routes

    // The host's custom RTSP port with IPv6: an unscoped ::1 maps to its interface through
    // the UDP-connect source address, and the wired one is tested first on that port.
    route_loopback_class = SF_ROUTE_INTERFACE_WIRED;
    const FakeCandidate custom[] = { { "fe80::a", "#32002", FAKE_ACCEPT }, { "::1", NULL, FAKE_ACCEPT } };
    d = run_route_start("custom-sentinel.local", "rtsp://ignored:50123", true, custom, 2, 0, &available, false);
    CHECK(available && fake_ports[0] == 50123 && fake_connect_order[0] == 1);
    CHECK(d.passes[0].port_category == LI_ROUTE_PORT_ALTERNATE && d.passes[0].candidates[1].egress == SF_ROUTE_EGRESS_WIRED);
    CHECK(d.selected.kind == LI_ROUTE_KIND_IPV6_LOOPBACK && d.selected.egress == SF_ROUTE_EGRESS_WIRED);

    // The policy works without diagnostics, and records nothing.
    d = run_route_start("wired-sentinel.local", NULL, false, both, 2, 0, &available, false);
    CHECK(!available && fake_connect_order[0] == 1);

    // Cancel during a held wired-first start: in progress, then an honest late record.
    int held_state, final_state; SFRouteDiagnostics held, final_record;
    CHECK(run_held_route_start(true, true, &held_state, &held, &final_record, &final_state) != 0);
    CHECK(held_state == SF_ROUTE_STATE_IN_PROGRESS && final_state == SF_ROUTE_STATE_CAPTURED);
    CHECK(final_record.passes[0].policy == SF_ROUTE_POLICY_WIRED_FIRST);

    // The policy belongs to one start: the next default start is resolver order again.
    route_test_policy = SF_ROUTE_POLICY_SYSTEM_ORDER;
    d = run_route_start("wired-sentinel.local", NULL, true, both, 2, 0, &available, false);
    CHECK(available && fake_connect_order[0] == 0 && d.passes[0].policy == SF_ROUTE_POLICY_SYSTEM_ORDER);
    CHECK(d.passes[0].candidates[1].egress == SF_ROUTE_EGRESS_NOT_EVALUATED);

    sf_route_self_test_set_interface_classifier(NULL);
}
// The video socket's receive-buffer record through the production bind-and-record path.
static int fake_receive_buffer_failure(int socket, int *size) { (void)socket; (void)size; errno = EINVAL; return -1; }
static int fake_receive_buffer_socket = -1;
static int fake_receive_buffer_sentinel(int socket, int *size) { fake_receive_buffer_socket = socket; *size = 1234567; return 0; }
static LI_RECEIVE_BUFFER bind_video_socket_record(const char *literal, int requested, bool enabled, bool *collected, int *bound) {
    struct sockaddr_storage local; memset(&local, 0, sizeof(local)); int length;
    struct sockaddr_in *v4 = (struct sockaddr_in *)&local; struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&local;
    if (inet_pton(AF_INET, literal, &v4->sin_addr) == 1) { v4->sin_family = AF_INET; v4->sin_len = sizeof(*v4); length = sizeof(*v4); }
    else { CHECK(inet_pton(AF_INET6, literal, &v6->sin6_addr) == 1); v6->sin6_family = AF_INET6; v6->sin6_len = sizeof(*v6); length = sizeof(*v6); }
    LiSetRouteDiagnosticsEnabled(enabled); routeDiagnosticsReset();
    *bound = LiRouteSelfTestBindVideoSocket(&local, length, requested);
    LI_ROUTE_DIAGNOSTICS record; *collected = LiGetRouteDiagnostics(&record);
    LiSetRouteDiagnosticsEnabled(false); routeDiagnosticsReset();
    return record.videoReceiveBuffer;
}
static void validate_video_receive_buffer(void) {
    // VideoStream.c: RTP_RECV_PACKETS_BUFFERED (2048) x (the app's 1392-byte packets + MAX_RTP_HEADER_SIZE).
    const int requested = 2048 * (1392 + MAX_RTP_HEADER_SIZE);
    bool collected; int bound;
    LI_RECEIVE_BUFFER b = bind_video_socket_record("127.0.0.1", requested, true, &collected, &bound);
    CHECK(collected && bound == 0 && b.state == LI_RECEIVE_BUFFER_MEASURED && b.requested == requested);
    CHECK(b.accepted && b.acceptedSize > 0 && b.acceptedSize <= requested);
    CHECK(b.granted > 0); // the kernel's own answer, not an estimate
    int ipv4_granted = b.granted;
    b = bind_video_socket_record("::1", requested, true, &collected, &bound);
    CHECK(collected && bound == 0 && b.state == LI_RECEIVE_BUFFER_MEASURED && b.accepted && b.granted > 0);

    // The grant is the query's answer for the bound socket itself, never the request.
    LI_ROUTE_SELF_TEST_HOOKS sentinel = { .getReceiveBuffer = fake_receive_buffer_sentinel };
    LiRouteDiagnosticsSelfTestSetHooks(&sentinel);
    b = bind_video_socket_record("127.0.0.1", requested, true, &collected, &bound);
    LiRouteDiagnosticsSelfTestSetHooks(NULL);
    CHECK(collected && bound == 0 && b.state == LI_RECEIVE_BUFFER_MEASURED && b.granted == 1234567 && fake_receive_buffer_socket >= 0);

    // A failed query keeps what is known and leaves the grant unavailable.
    LI_ROUTE_SELF_TEST_HOOKS failing = { .getReceiveBuffer = fake_receive_buffer_failure };
    LiRouteDiagnosticsSelfTestSetHooks(&failing);
    b = bind_video_socket_record("127.0.0.1", requested, true, &collected, &bound);
    LiRouteDiagnosticsSelfTestSetHooks(NULL);
    CHECK(collected && bound == 0 && b.state == LI_RECEIVE_BUFFER_QUERY_FAILED && b.granted == 0);
    CHECK(b.requested == requested && b.accepted);

    // No socket: an address this machine does not hold cannot be bound.
    b = bind_video_socket_record("192.0.2.1", requested, true, &collected, &bound);
    CHECK(collected && bound != 0 && b.state == LI_RECEIVE_BUFFER_BIND_FAILED && !b.accepted && b.granted == 0);
    CHECK(b.requested == requested);

    // Opt-out records nothing, though the socket binds exactly as before.
    b = bind_video_socket_record("127.0.0.1", requested, false, &collected, &bound);
    CHECK(!collected && bound == 0 && b.state == LI_RECEIVE_BUFFER_NOT_REACHED && b.requested == 0);
    (void)ipv4_granted;
}
// IPv4 first: the IPv4 group is tested before the rest, each in resolver order, with
// IPv6 as the fallback and no interface classification.
static void validate_route_ipv4_first(void) {
    bool available;
    const FakeCandidate mixed[] = { { "::1", NULL, FAKE_ACCEPT }, { "fe80::a", "#32002", FAKE_ACCEPT },
        { "127.0.0.1", NULL, FAKE_ACCEPT } };
    route_test_policy = SF_ROUTE_POLICY_IPV4_FIRST;
    SFRouteDiagnostics d = run_route_start("ipv4-sentinel.local", NULL, true, mixed, 3, 0, &available, false);
    CHECK(available && fake_port_count == 1 && fake_connect_order[0] == 2);
    CHECK(d.passes[0].policy == SF_ROUTE_POLICY_IPV4_FIRST && d.passes[0].selected_position == 3);
    for (int i = 0; i < 3; ++i) CHECK(d.passes[0].candidates[i].egress == SF_ROUTE_EGRESS_NOT_EVALUATED);
    CHECK(d.selected.kind == LI_ROUTE_KIND_IPV4_LOOPBACK && d.selected.test_order == 1);
    // IPv4 refused: IPv6 stays the fallback, in resolver order.
    const FakeCandidate v4_down[] = { { "::1", NULL, FAKE_ACCEPT }, { "fe80::a", "#32002", FAKE_ACCEPT },
        { "127.0.0.1", NULL, FAKE_REFUSE } };
    d = run_route_start("ipv4-sentinel.local", NULL, true, v4_down, 3, 0, &available, false);
    CHECK(available && fake_port_count == 2 && fake_connect_order[0] == 2 && fake_connect_order[1] == 0);
    CHECK(d.passes[0].candidates[2].outcome == LI_ROUTE_OUTCOME_REJECTED && d.passes[0].candidates[0].test_order == 2);
    CHECK(d.selected.kind == LI_ROUTE_KIND_IPV6_LOOPBACK);
    // No IPv4 candidate: resolver order.
    const FakeCandidate v6_only[] = { { "::1", NULL, FAKE_ACCEPT }, { "fe80::a", "#32002", FAKE_ACCEPT } };
    d = run_route_start("ipv4-sentinel.local", NULL, true, v6_only, 2, 0, &available, false);
    CHECK(available && fake_connect_order[0] == 0 && d.passes[0].selected_position == 1);
    // Applies without diagnostics too, and only to that start.
    d = run_route_start("ipv4-sentinel.local", NULL, false, mixed, 3, 0, &available, false);
    CHECK(!available && fake_connect_order[0] == 2);
    route_test_policy = SF_ROUTE_POLICY_SYSTEM_ORDER;
    d = run_route_start("ipv4-sentinel.local", NULL, true, mixed, 3, 0, &available, false);
    CHECK(available && fake_connect_order[0] == 0 && d.passes[0].policy == SF_ROUTE_POLICY_SYSTEM_ORDER);
}

// Interface binding with real sockets on loopback: common-c's TCP, UDP and ENet sockets
// carry IP_BOUND_IF/IPV6_BOUND_IF, a changed or vanished interface refuses the socket,
// and clearing leaves later sockets unbound.
static unsigned bound_name_index;
static unsigned bound_name_to_index(const char *name) { (void)name; return bound_name_index; }
static int socket_bound_index(int s, int family) {
    int value = -1; socklen_t length = sizeof(value);
    CHECK(getsockopt(s, family == AF_INET6 ? IPPROTO_IPV6 : IPPROTO_IP, family == AF_INET6 ? IPV6_BOUND_IF : IP_BOUND_IF, &value, &length) == 0);
    return value;
}
static int listen_loopback(int family, const char *literal, unsigned scope, unsigned short *port) {
    int s = socket(family, SOCK_STREAM, IPPROTO_TCP); CHECK(s >= 0);
    struct sockaddr_storage address; memset(&address, 0, sizeof(address)); socklen_t length;
    if (family == AF_INET) {
        struct sockaddr_in *v4 = (struct sockaddr_in *)&address; v4->sin_family = AF_INET; v4->sin_len = sizeof(*v4);
        CHECK(inet_pton(AF_INET, literal, &v4->sin_addr) == 1); length = sizeof(*v4);
    } else {
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&address; v6->sin6_family = AF_INET6; v6->sin6_len = sizeof(*v6);
        CHECK(inet_pton(AF_INET6, literal, &v6->sin6_addr) == 1); v6->sin6_scope_id = scope; length = sizeof(*v6);
    }
    CHECK(bind(s, (struct sockaddr *)&address, length) == 0 && listen(s, 8) == 0);
    CHECK(getsockname(s, (struct sockaddr *)&address, &length) == 0);
    *port = ntohs(family == AF_INET ? ((struct sockaddr_in *)&address)->sin_port : ((struct sockaddr_in6 *)&address)->sin6_port);
    return s;
}
static void validate_bound_interface(unsigned loopback) {
    LI_BOUND_INTERFACE_STATUS status;
    CHECK(LiSetBoundInterface(0, "lo0") == -1 && LiSetBoundInterface(loopback, "") == -1);
    CHECK(LiSetBoundInterface(loopback + 977, "lo0") == -1); // the name has another index
    LiGetBoundInterfaceStatus(&status); CHECK(status.index == 0);
    CHECK(LiSetBoundInterface(loopback, "lo0") == 0);
    const int families[] = { AF_INET, AF_INET6 };
    for (int f = 0; f < 2; ++f) {
        SOCKET tcp = createSocket(families[f], SOCK_STREAM, IPPROTO_TCP, false);
        SOCKET udp = createSocket(families[f], SOCK_DGRAM, IPPROTO_UDP, false);
        CHECK(tcp != INVALID_SOCKET && udp != INVALID_SOCKET);
        CHECK(socket_bound_index(tcp, families[f]) == (int)loopback && socket_bound_index(udp, families[f]) == (int)loopback);
        closeSocket(tcp); closeSocket(udp);
        unsigned enet = 0; CHECK(LiBoundSelfTestCreateEnetHost(families[f], &enet) == 0 && enet == loopback);
    }
    // A real bound TCP connect over loopback reaches a listener.
    unsigned short port; int listener = listen_loopback(AF_INET, "127.0.0.1", 0, &port);
    struct sockaddr_storage target; memset(&target, 0, sizeof(target));
    struct sockaddr_in *v4 = (struct sockaddr_in *)&target; v4->sin_family = AF_INET; v4->sin_len = sizeof(*v4);
    inet_pton(AF_INET, "127.0.0.1", &v4->sin_addr);
    SOCKET connected = connectTcpSocket(&target, sizeof(*v4), port, 2);
    CHECK(connected != INVALID_SOCKET && socket_bound_index(connected, AF_INET) == (int)loopback);
    int accepted = accept(listener, NULL, NULL); CHECK(accepted >= 0); close(accepted);
    closeSocket(connected); close(listener);
    LiGetBoundInterfaceStatus(&status);
    CHECK(status.index == loopback && status.tcpSockets == 3 && status.udpSockets == 2 && status.enetSockets == 2);
    CHECK(status.failures == 0 && status.firstFailure == LI_BOUND_FAILURE_NONE);
    // The name now maps to another index, then to none: each socket is refused, never unbound.
    LiBoundSelfTestSetNameToIndex(bound_name_to_index);
    bound_name_index = loopback + 977;
    CHECK(createSocket(AF_INET, SOCK_DGRAM, IPPROTO_UDP, false) == INVALID_SOCKET);
    unsigned enet = 99; CHECK(LiBoundSelfTestCreateEnetHost(AF_INET6, &enet) == -1);
    bound_name_index = 0;
    CHECK(createSocket(AF_INET6, SOCK_STREAM, IPPROTO_TCP, false) == INVALID_SOCKET);
    LiGetBoundInterfaceStatus(&status);
    CHECK(status.failures == 3 && status.firstFailure == LI_BOUND_FAILURE_INTERFACE_CHANGED);
    LiBoundSelfTestSetNameToIndex(NULL);
    LiClearBoundInterface();
    LiGetBoundInterfaceStatus(&status); CHECK(status.index == 0 && status.tcpSockets == 0 && status.failures == 0);
    SOCKET plain = createSocket(AF_INET, SOCK_STREAM, IPPROTO_TCP, false);
    CHECK(plain != INVALID_SOCKET && socket_bound_index(plain, AF_INET) == 0); closeSocket(plain);
    unsigned none = 99; CHECK(LiBoundSelfTestCreateEnetHost(AF_INET, &none) == 0 && none == 0);
}

// A stream's binding through the bridge: active for its start, released after a failed
// start returns, refused (without an unbound start) for a stale identity, never inherited.
static SFStreamConfiguration bound_stream_config(unsigned index, const char *name) {
    SFStreamConfiguration config = { .address = "127.0.0.1", .app_version = "7.1.431.0",
        .server_codec_support = 0x100, .video_formats = 0x100, .width = 1920, .height = 1080, .fps = 60,
        .bitrate_kbps = 20000, .has_permissions = true, .permissions = 0, .audio_channels = 2,
        .bound_interface_index = index };
    if (name) strlcpy(config.bound_interface_name, name, sizeof(config.bound_interface_name));
    return config;
}
static void validate_bound_stream(unsigned loopback) {
    SFStreamConfiguration config = bound_stream_config(loopback, NULL);
    CHECK(!sf_stream_create(&config, (SFStreamCallbacks){0}, NULL)); // index without a name
    config = bound_stream_config(loopback, "lo0"); memset(config.bound_interface_name, 'e', sizeof(config.bound_interface_name));
    CHECK(!sf_stream_create(&config, (SFStreamCallbacks){0}, NULL)); // unterminated name
    config = bound_stream_config(0, NULL); config.route_policy = 3;
    CHECK(!sf_stream_create(&config, (SFStreamCallbacks){0}, NULL)); // unknown policy

    config = bound_stream_config(loopback, "lo0");
    SFStream *bound = sf_stream_create(&config, (SFStreamCallbacks){0}, NULL); CHECK(bound);
    SFBoundInterfaceStatus s; sf_stream_bound_interface_status(bound, &s); CHECK(s.state == SF_BOUND_NOT_REQUESTED);
    int result = sf_stream_start(bound);
    CHECK(result != 0 && result != -20005); // the loopback RTSP connect is refused locally
    sf_stream_bound_interface_status(bound, &s);
    CHECK(s.state == SF_BOUND_ACTIVE && s.tcp_sockets + s.udp_sockets > 0 && s.failures == 0);
    LI_BOUND_INTERFACE_STATUS global; LiGetBoundInterfaceStatus(&global); CHECK(global.index == 0); // released
    sf_stream_destroy(bound);

    config = bound_stream_config(loopback + 977, "lo0");
    SFStream *stale = sf_stream_create(&config, (SFStreamCallbacks){0}, NULL); CHECK(stale);
    CHECK(sf_stream_start(stale) == -20005);
    sf_stream_bound_interface_status(stale, &s); CHECK(s.state == SF_BOUND_REFUSED && s.tcp_sockets == 0);
    SFRouteDiagnostics d; CHECK(sf_stream_route_diagnostics(stale, &d) == SF_ROUTE_STATE_NONE);
    sf_stream_destroy(stale);

    config = bound_stream_config(0, NULL);
    SFStream *plain = sf_stream_create(&config, (SFStreamCallbacks){0}, NULL); CHECK(plain);
    result = sf_stream_start(plain); CHECK(result != 0 && result != -20001); // the gate was released
    sf_stream_bound_interface_status(plain, &s); CHECK(s.state == SF_BOUND_NOT_REQUESTED);
    LiGetBoundInterfaceStatus(&global); CHECK(global.index == 0 && global.tcpSockets == 0);
    sf_stream_destroy(plain);
}

// The wired probe with real bound sockets: loopback stands in for the wired interface.
static unsigned probe_wired_index;
static uint8_t probe_interface_class(uint32_t index) {
    return index == probe_wired_index ? SF_ROUTE_INTERFACE_WIRED : SF_ROUTE_INTERFACE_OTHER;
}
static void validate_wired_probe(unsigned loopback) {
    SFWiredProbe r;
    sf_wired_route_probe(NULL, 1, 100, NULL, &r); CHECK(r.result == SF_WIRED_PROBE_INVALID);
    sf_wired_route_probe("127.0.0.1", 0, 100, NULL, &r); CHECK(r.result == SF_WIRED_PROBE_INVALID);
    sf_route_self_test_set_interface_classifier(probe_interface_class);
    probe_wired_index = 0; // nothing wired
    sf_wired_route_probe("127.0.0.1", 47989, 200, NULL, &r);
    CHECK(r.result == SF_WIRED_PROBE_NO_INTERFACE && r.wired_interfaces == 0 && r.attempts == 0);
    probe_wired_index = loopback;

    unsigned short p4; int l4 = listen_loopback(AF_INET, "127.0.0.1", 0, &p4);
    sf_wired_route_probe("127.0.0.1", p4, 1000, NULL, &r);
    CHECK(r.result == SF_WIRED_PROBE_REACHABLE && r.wired_interfaces == 1 && r.attempts == 1 && r.routes == 1);
    CHECK(!strcmp(r.routes_found[0].address, "127.0.0.1") && !strcmp(r.routes_found[0].interface_name, "lo0"));
    CHECK(r.routes_found[0].interface_index == loopback && r.routes_found[0].family == 4);
    // A name with IPv4 and IPv6 addresses, only IPv4 listening: one route, both tried.
    sf_wired_route_probe("localhost", p4, 1000, NULL, &r);
    CHECK(r.result == SF_WIRED_PROBE_REACHABLE && r.attempts >= 2 && r.routes == 1);
    CHECK(!strcmp(r.routes_found[0].address, "127.0.0.1"));
    close(l4);
    // Closed port: wired present, nothing reachable.
    sf_wired_route_probe("127.0.0.1", p4, 1000, NULL, &r);
    CHECK(r.result == SF_WIRED_PROBE_UNREACHABLE && r.attempts == 1 && r.routes == 0);

    // A scoped IPv6 address is probed only on its own interface and keeps its scope.
    unsigned short p6; int l6 = listen_loopback(AF_INET6, "fe80::1", loopback, &p6);
    sf_wired_route_probe("fe80::1%lo0", p6, 1000, NULL, &r);
    CHECK(r.result == SF_WIRED_PROBE_REACHABLE && r.routes == 1 && r.routes_found[0].family == 6);
    CHECK(!strcmp(r.routes_found[0].address, "fe80::1%lo0") && r.routes_found[0].interface_index == loopback);
    close(l6);
    // A scope that is not a wired interface is never attempted.
    probe_wired_index = loopback + 977;
    sf_wired_route_probe("fe80::1%lo0", p6, 200, NULL, &r);
    CHECK(r.result == SF_WIRED_PROBE_NO_INTERFACE);
    probe_wired_index = loopback;

    // Cancellation before or during the wait, and an unresolvable name.
    SFProbeCancel *cancel = sf_probe_cancel_create(); CHECK(cancel);
    sf_probe_cancel_signal(cancel);
    sf_wired_route_probe("127.0.0.1", 47989, 5000, cancel, &r); CHECK(r.result == SF_WIRED_PROBE_CANCELLED && r.routes == 0);
    sf_probe_cancel_destroy(cancel);
    sf_wired_route_probe("swiftlight-probe.invalid", 47989, 200, NULL, &r);
    CHECK(r.result == SF_WIRED_PROBE_RESOLVE_FAILED);
    sf_route_self_test_set_interface_classifier(NULL);
}

static void validate_route_diagnostics(void) {
    LI_ROUTE_SELF_TEST_HOOKS hooks = { fake_getaddrinfo, fake_freeaddrinfo, fake_connect };
    LiRouteDiagnosticsSelfTestSetHooks(&hooks);
    bool available;
    const unsigned loopback = if_nametoindex("lo0"); CHECK(loopback != 0);

    // Ordered candidates, each test outcome, and the kept loopback endpoint at the end.
    const FakeCandidate ordered[] = {
        { "fe80::1", "lo0", FAKE_TIMEOUT }, { "10.1.2.3", NULL, FAKE_REFUSE },
        { "fd00::5", NULL, FAKE_UNREACHABLE }, { "2001:db8::7", NULL, FAKE_REFUSE },
        { "127.0.0.1", NULL, FAKE_ACCEPT }, { "192.168.4.4", NULL, FAKE_ACCEPT } };
    SFRouteDiagnostics d = run_route_start("privacy-sentinel-host.local", NULL, true, ordered, 6, 0, &available, true);
    CHECK(available && d.input_kind == LI_ROUTE_INPUT_MDNS_NAME && d.stage == LI_ROUTE_STAGE_SELECTED);
    CHECK(d.pass_total == 1 && d.passes_recorded == 1 && fake_resolutions == 1);
    CHECK(fake_port_count == 5 && fake_ports[0] == 47984 && fake_ports[4] == 47984); // sixth never tested
    SFRoutePass p = d.passes[0];
    CHECK(p.port_category == LI_ROUTE_PORT_STANDARD_HTTPS && p.requested_family == LI_ROUTE_FAMILY_UNAVAILABLE);
    CHECK(p.result == LI_ROUTE_PASS_SELECTED && p.candidate_total == 6 && p.candidates_recorded == 6 && p.selected_position == 5);
    CHECK(p.candidates[0].kind == LI_ROUTE_KIND_IPV6_LINK_LOCAL && p.candidates[0].outcome == LI_ROUTE_OUTCOME_TIMED_OUT);
    CHECK(p.candidates[0].interface_class == SF_ROUTE_INTERFACE_LOOPBACK); // lo0's functional type
    CHECK(p.candidates[1].kind == LI_ROUTE_KIND_IPV4_PRIVATE && p.candidates[1].outcome == LI_ROUTE_OUTCOME_REJECTED);
    CHECK(p.candidates[1].interface_class == SF_ROUTE_INTERFACE_UNSCOPED);
    CHECK(p.candidates[2].kind == LI_ROUTE_KIND_IPV6_UNIQUE_LOCAL && p.candidates[2].outcome == LI_ROUTE_OUTCOME_REJECTED);
    CHECK(p.candidates[3].kind == LI_ROUTE_KIND_IPV6_GLOBAL && p.candidates[3].interface_class == SF_ROUTE_INTERFACE_UNSCOPED);
    CHECK(p.candidates[4].kind == LI_ROUTE_KIND_IPV4_LOOPBACK && p.candidates[4].outcome == LI_ROUTE_OUTCOME_ACCEPTED);
    CHECK(p.candidates[5].outcome == LI_ROUTE_OUTCOME_NOT_REACHED);
    CHECK(d.selected_available && d.selected.family == LI_ROUTE_FAMILY_IPV4 && d.selected.kind == LI_ROUTE_KIND_IPV4_LOOPBACK);
    CHECK(d.video_receive_buffer.state == SF_RECEIVE_BUFFER_NOT_REACHED && d.video_receive_buffer.requested == 0);
    // Later real stage fails on loopback; the record was already complete at that event.
    CHECK(route_failed_stage > STAGE_NAME_RESOLUTION && route_event_available);
    CHECK(!memcmp(&route_event_record, &d, sizeof(d)));

    // A single candidate is kept without a test, as in production.
    const FakeCandidate single[] = { { "127.0.0.1", NULL, FAKE_REFUSE } };
    d = run_route_start("198.51.100.9", NULL, true, single, 1, 0, &available, false);
    CHECK(available && d.input_kind == LI_ROUTE_INPUT_NUMERIC_IPV4 && fake_port_count == 0);
    CHECK(d.passes[0].candidates[0].outcome == LI_ROUTE_OUTCOME_NOT_TESTED && d.passes[0].selected_position == 1);
    CHECK(d.selected_available && d.selected.kind == LI_ROUTE_KIND_IPV4_LOOPBACK);

    // Truncation keeps the honest total and the kept position beyond the recorded eight.
    FakeCandidate many[10];
    static const char *rejected[] = { "10.0.0.1", "10.0.0.2", "10.0.0.3", "10.0.0.4", "10.0.0.5",
        "10.0.0.6", "10.0.0.7", "10.0.0.8", "10.0.0.9" };
    for (int i = 0; i < 9; ++i) many[i] = (FakeCandidate){ rejected[i], NULL, FAKE_REFUSE };
    many[9] = (FakeCandidate){ "::1", NULL, FAKE_ACCEPT };
    d = run_route_start("dns-sentinel.example", NULL, true, many, 10, 0, &available, false);
    CHECK(available && d.input_kind == LI_ROUTE_INPUT_DNS_NAME);
    CHECK(d.passes[0].candidate_total == 10 && d.passes[0].candidates_recorded == SF_ROUTE_MAX_CANDIDATES);
    CHECK(d.passes[0].selected_position == 10 && d.selected_available && d.selected.kind == LI_ROUTE_KIND_IPV6_LOOPBACK);
    CHECK(d.selected.interface_class == SF_ROUTE_INTERFACE_UNSCOPED);

    // Resolver failure on every standard port: failure before streaming, no kept endpoint.
    d = run_route_start("failing-sentinel.local", NULL, true, NULL, 0, EAI_NONAME, &available, false);
    CHECK(available && d.stage == LI_ROUTE_STAGE_RESOLUTION_FAILED && !d.selected_available);
    CHECK(d.pass_total == 3 && d.passes_recorded == 3 && fake_resolutions == 3);
    CHECK(d.passes[0].port_category == LI_ROUTE_PORT_STANDARD_HTTPS && d.passes[1].port_category == LI_ROUTE_PORT_STANDARD_HTTP);
    CHECK(d.passes[2].port_category == LI_ROUTE_PORT_STANDARD_RTSP);
    for (int i = 0; i < 3; ++i) CHECK(d.passes[i].result == LI_ROUTE_PASS_RESOLVER_FAILED && d.passes[i].candidate_total == 0);
    CHECK(route_failed_stage == STAGE_NAME_RESOLUTION && route_event_available);
    CHECK(route_event_record.stage == LI_ROUTE_STAGE_RESOLUTION_FAILED && !memcmp(&route_event_record, &d, sizeof(d)));

    // No working candidate, and the host's advertised RTSP port selects the alternate branch.
    const FakeCandidate dead[] = { { "fe80::2", "lo0", FAKE_REFUSE }, { "10.9.9.9", NULL, FAKE_TIMEOUT } };
    d = run_route_start("[fe80::2%lo0]", "rtsp://ignored:50123", true, dead, 2, 0, &available, false);
    CHECK(available && d.stage == LI_ROUTE_STAGE_RESOLUTION_FAILED && d.pass_total == 2);
    CHECK(d.input_kind == LI_ROUTE_INPUT_DNS_NAME); // bracketed text is not a numeric literal to common-c
    CHECK(d.passes[0].port_category == LI_ROUTE_PORT_ALTERNATE && d.passes[1].port_category == LI_ROUTE_PORT_ALTERNATE);
    CHECK(d.passes[0].result == LI_ROUTE_PASS_NO_WORKING_ADDRESS && d.passes[0].candidates[1].outcome == LI_ROUTE_OUTCOME_TIMED_OUT);
    CHECK(fake_ports[0] == 50123);

    // A private IPv4 literal resolved to one synthesized IPv6 address takes the IPv4 fallback.
    const FakeCandidate synthesized[] = { { "64:ff9b::a00:5", NULL, FAKE_REFUSE } };
    d = run_route_start("10.0.0.5", NULL, true, synthesized, 1, 0, &available, false);
    CHECK(available && d.input_kind == LI_ROUTE_INPUT_NUMERIC_IPV4 && d.pass_total == 6 && d.passes_recorded == 6);
    CHECK(d.passes[0].requested_family == LI_ROUTE_FAMILY_UNAVAILABLE && d.passes[0].candidates[0].outcome == LI_ROUTE_OUTCOME_REJECTED);
    CHECK(d.passes[1].requested_family == LI_ROUTE_FAMILY_IPV4 && d.passes[1].result == LI_ROUTE_PASS_RESOLVER_FAILED);
    CHECK(!d.selected_available);

    // A start rejected before any stage is still collected, honestly not reached.
    route_codec_support = 0;
    d = run_route_start("privacy-sentinel-host.local", NULL, true, ordered, 6, 0, &available, false);
    CHECK(available && d.stage == LI_ROUTE_STAGE_NOT_REACHED && d.input_kind == LI_ROUTE_INPUT_UNAVAILABLE);
    CHECK(d.pass_total == 0 && !d.selected_available && fake_resolutions == 0);
    route_codec_support = 0x100;

    // Opt-out records nothing, and nothing leaks from the earlier enabled start.
    d = run_route_start("privacy-sentinel-host.local", NULL, false, ordered, 6, 0, &available, false);
    CHECK(!available && fake_resolutions == 1);
    const unsigned char *bytes = (const unsigned char *)&d;
    for (size_t i = 0; i < sizeof(d); ++i) CHECK(bytes[i] == 0);
    validate_route_pending_and_scope(loopback);
    validate_route_wired_first(loopback);
    validate_route_ipv4_first();
    validate_video_receive_buffer();
    LiRouteDiagnosticsSelfTestSetHooks(NULL);
}

extern int sf_common_select_pyrowave_format(uint32_t server_formats, uint32_t client_formats);
extern bool sf_common_pyrowave_bitstream_compatible(const char *sdp);
static void validate_pyrowave_negotiation(void) {
    const uint32_t profiles[] = { VIDEO_FORMAT_PYROWAVE, VIDEO_FORMAT_PYROWAVE_444,
        VIDEO_FORMAT_PYROWAVE_HDR10, VIDEO_FORMAT_PYROWAVE_HDR10_444 };
    const uint32_t server_profiles[] = { SCM_PYROWAVE, SCM_PYROWAVE_444, SCM_PYROWAVE_HDR10, SCM_PYROWAVE_HDR10_444 };
    CHECK(sf_common_select_pyrowave_format(SCM_MASK_PYROWAVE, VIDEO_FORMAT_MASK_PYROWAVE) == VIDEO_FORMAT_PYROWAVE_HDR10_444);
    CHECK(sf_common_select_pyrowave_format(SCM_HEVC, VIDEO_FORMAT_MASK_PYROWAVE) == 0);
    CHECK(sf_common_pyrowave_bitstream_compatible("a=rtpmap:99 PYROWAVE/90000\r\na=x-ss-pyrowave.bitstream:186f0393\r\n"));
    CHECK(sf_common_pyrowave_bitstream_compatible("a=rtpmap:99 PYROWAVE/90000\r\n")); // legacy unknown revision
    CHECK(!sf_common_pyrowave_bitstream_compatible("a=x-ss-pyrowave.bitstream:deadbeef\r\n"));
    CHECK(!sf_common_pyrowave_bitstream_compatible("a=x-ss-pyrowave.bitstream:186f0393123456789012345678901234567890\r\n"));
    CHECK(!sf_common_pyrowave_bitstream_compatible("a=x-unrelated.x-ss-pyrowave.bitstream:186f0393\r\na=x-ss-pyrowave.bitstream:bad00000\r\n"));
    AppVersionQuad[0] = 7; AppVersionQuad[1] = 1; AppVersionQuad[2] = 431; AppVersionQuad[3] = -1;
    RemoteAddr.ss_family = AF_INET;
    ((struct sockaddr_in *)&RemoteAddr)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    VideoPortNumber = 47998;
    StreamConfig = (STREAM_CONFIGURATION) { .width = 1920, .height = 1080, .fps = 120,
        .bitrate = 1000000, .packetSize = 1392, .streamingRemotely = STREAM_CFG_LOCAL,
        .audioConfiguration = AUDIO_CONFIGURATION_STEREO, .colorSpace = COLORSPACE_REC_709,
        .colorRange = COLOR_RANGE_LIMITED };
    for (unsigned i = 0; i < 4; ++i) {
        CHECK(sf_common_select_pyrowave_format(SCM_MASK_PYROWAVE, profiles[i]) == (int)profiles[i]);
        CHECK(sf_common_select_pyrowave_format(server_profiles[i], profiles[(i + 1) % 4]) == 0);
        NegotiatedVideoFormat = (int)profiles[i];
        int length = 0; char *sdp = getSdpPayloadForStreamConfig(14, &length); CHECK(sdp && length > 0);
        CHECK(strstr(sdp, "a=x-nv-vqos[0].bitStreamFormat:3 \r\n"));
        CHECK(strstr(sdp, "a=x-ss-video[0].pyrowaveAdaptiveFec:0 \r\n"));
        CHECK(strstr(sdp, "a=x-ss-video[0].pyrowaveAdaptiveBitrate:0 \r\n"));
        CHECK(strstr(sdp, "a=x-ss-video[0].pyrowaveFeatures:1 \r\n"));
        CHECK(strstr(sdp, i >= 2 ? "a=x-nv-video[0].dynamicRangeMode:1 \r\n" : "a=x-nv-video[0].dynamicRangeMode:0 \r\n"));
        CHECK(strstr(sdp, i & 1 ? "a=x-ss-video[0].chromaSamplingType:1 \r\n" : "a=x-ss-video[0].chromaSamplingType:0 \r\n"));
        free(sdp);
    }
}
static void depacketize_pyrowave_packet(unsigned frame, unsigned index, uint8_t flags, int payload_length, bool lost, bool record_start) {
    const size_t storage_length = MAX_RTP_HEADER_SIZE + 64;
    char *storage = calloc(1, storage_length + sizeof(RTPV_QUEUE_ENTRY)); CHECK(storage);
    PRTP_PACKET rtp = (PRTP_PACKET)storage;
    rtp->header = FLAG_EXTENSION; rtp->sequenceNumber = index + 1; rtp->timestamp = frame * 750;
    PNV_VIDEO_PACKET packet = (PNV_VIDEO_PACKET)(storage + MAX_RTP_HEADER_SIZE);
    packet->frameIndex = frame; packet->streamPacketIndex = index << 8; packet->flags = flags;
    packet->extraFlags = record_start ? NV_VIDEO_PACKET_EXTRA_FLAG_PYROWAVE_RECORD_START : 0;
    uint8_t *payload = (uint8_t *)(packet + 1);
    if (!lost) memset(payload, 0xA5, payload_length);
    if (flags & FLAG_SOF) {
        payload[0] = 1; payload[1] = 3; payload[2] = 0; payload[3] = 2;
        payload[4] = flags & FLAG_EOF ? payload_length : 7; payload[5] = 0;
        payload[6] = 1; payload[7] = 0;
        // An Annex B-looking prefix must remain untouched in an independent PyroWave payload.
        if (payload_length >= 12) { payload[8] = 0; payload[9] = 0; payload[10] = 1; payload[11] = 0x67; }
    }
    PRTPV_QUEUE_ENTRY entry = (PRTPV_QUEUE_ENTRY)(storage + storage_length);
    *entry = (RTPV_QUEUE_ENTRY) { .packet = rtp, .receiveTimeUs = 1000 + index,
        .lastRequiredPacketReceiveTimeUs = frame == 1 ? 0 : 1500 + frame,
        .fecReadyTimeUs = 2000 + frame, .transportPartial = frame == 1,
        .presentationTimeUs = frame * 8333, .rtpTimestamp = rtp->timestamp,
        .length = MAX_RTP_HEADER_SIZE + sizeof(NV_VIDEO_PACKET) + payload_length, .isLost = lost };
    queueRtpPacket(entry);
}
static void validate_pyrowave_depacketizer(void) {
    NegotiatedVideoFormat = VIDEO_FORMAT_PYROWAVE;
    VideoCallbacks.capabilities = CAPABILITY_PULL_RENDERER;
    ReferenceFrameInvalidationSupported = false;
    SS_HDR_METADATA metadata = { .displayPrimaries = {{32000, 16500}, {15000, 30000}, {7500, 3000}},
        .whitePoint = {15635, 16450}, .maxDisplayLuminance = 1000, .minDisplayLuminance = 1,
        .maxContentLightLevel = 1200, .maxFrameAverageLightLevel = 400, .maxFullFrameLuminance = 500 };
    sf_common_publish_hdr_state(true, &metadata);
    initializeVideoDepacketizer(64);
    depacketize_pyrowave_packet(1, 0, FLAG_SOF | FLAG_CONTAINS_PIC_DATA, 48, false, true);
    depacketize_pyrowave_packet(1, 1, FLAG_CONTAINS_PIC_DATA, 48, true, false);
    depacketize_pyrowave_packet(1, 2, FLAG_EOF | FLAG_CONTAINS_PIC_DATA, 48, false, true);
    // State can change while the completed AU is still queued. Its captured color must not.
    sf_common_publish_hdr_state(false, NULL);
    VIDEO_FRAME_HANDLE handle; PDECODE_UNIT du;
    CHECK(LiPollNextVideoFrame(&handle, &du));
    CHECK(du->fullLength == 95 && du->pyrowaveCriticalPackets == 1 && du->frameType == FRAME_TYPE_IDR);
    CHECK(du->lastRequiredPacketReceiveTimeUs == 0 && du->fecReadyTimeUs == 2001 && du->transportPartial);
    CHECK(du->queueOfferTimeUs >= du->enqueueTimeUs && du->queueOfferTimeUs != 0);
    CHECK(du->hdrActive && du->hdrMetadataValid && !memcmp(&du->hdrMetadata, &metadata, sizeof(metadata)));
    PLENTRY entry = du->bufferList;
    CHECK(entry && entry->length == 40 && entry->bufferType == BUFFER_TYPE_RECORD_START);
    CHECK(!memcmp(entry->data, "\0\0\1\x67", 4));
    entry = entry->next; CHECK(entry && entry->length == 48 && entry->bufferType == BUFFER_TYPE_LOST);
    entry = entry->next; CHECK(entry && entry->length == 7 && entry->bufferType == BUFFER_TYPE_RECORD_START && !entry->next);
    LiCompleteVideoFrame(handle, DR_OK);
    // A truncated frame header is rejected; the next independent frame is accepted.
    depacketize_pyrowave_packet(2, 3, FLAG_SOF | FLAG_EOF | FLAG_CONTAINS_PIC_DATA, 4, false, true);
    CHECK(!LiPollNextVideoFrame(&handle, &du));
    depacketize_pyrowave_packet(3, 4, FLAG_SOF | FLAG_EOF | FLAG_CONTAINS_PIC_DATA, 16, false, true);
    CHECK(LiPollNextVideoFrame(&handle, &du)); CHECK(du->fullLength == 8 && du->frameNumber == 3);
    CHECK(!du->hdrActive && !du->hdrMetadataValid);
    CHECK(du->lastRequiredPacketReceiveTimeUs == 1503 && du->fecReadyTimeUs == 2003 && !du->transportPartial);
    CHECK(du->queueOfferTimeUs >= du->enqueueTimeUs && du->queueOfferTimeUs != 0);
    LiCompleteVideoFrame(handle, DR_OK);
    stopVideoDepacketizer(); destroyVideoDepacketizer();
}
typedef struct { _Atomic bool done; } HDRSnapshotRace;
static void *hdr_snapshot_reader(void *context) {
    HDRSnapshotRace *race = context;
    do {
        bool active, valid; SS_HDR_METADATA metadata;
        sf_common_hdr_snapshot(&active, &valid, &metadata);
        CHECK(active == valid);
        if (active) {
            CHECK(metadata.displayPrimaries[0].x == 111 && metadata.displayPrimaries[1].y == 222);
            CHECK(metadata.whitePoint.x == 333 && metadata.maxDisplayLuminance == 444);
            CHECK(metadata.minDisplayLuminance == 555 && metadata.maxContentLightLevel == 666);
            CHECK(metadata.maxFrameAverageLightLevel == 777 && metadata.maxFullFrameLuminance == 888);
        }
        else CHECK(metadata.maxDisplayLuminance == 0 && metadata.maxContentLightLevel == 0);
    } while (!atomic_load(&race->done));
    return NULL;
}
static void validate_hdr_snapshot_race(void) {
    SS_HDR_METADATA metadata = { .displayPrimaries = {{111, 0}, {0, 222}, {0, 0}}, .whitePoint = {333, 0},
        .maxDisplayLuminance = 444, .minDisplayLuminance = 555, .maxContentLightLevel = 666,
        .maxFrameAverageLightLevel = 777, .maxFullFrameLuminance = 888 };
    sf_common_publish_hdr_state(true, &metadata);
    SS_HDR_METADATA official = {0}; CHECK(LiGetCurrentHostDisplayHdrMode()); CHECK(LiGetHdrMetadata(&official));
    CHECK(!memcmp(&official, &metadata, sizeof(metadata)));
    sf_common_publish_hdr_state(false, NULL); CHECK(!LiGetCurrentHostDisplayHdrMode()); CHECK(!LiGetHdrMetadata(&official));
    HDRSnapshotRace race = {0}; pthread_t reader; CHECK(!pthread_create(&reader, NULL, hdr_snapshot_reader, &race));
    for (unsigned i = 0; i < 100000; ++i) sf_common_publish_hdr_state((i & 1) != 0, i & 1 ? &metadata : NULL);
    atomic_store(&race.done, true); CHECK(!pthread_join(reader, NULL));
    sf_common_publish_hdr_state(false, NULL);
}

typedef struct { SFAudioRing *ring; unsigned count; } Stress;
static void *producer(void *context) {
    Stress *s = context;
    for (unsigned i = 1; i <= s->count; ++i) {
        float sample[2] = {(float)i, -(float)i};
        while (!sf_audio_ring_write(s->ring, sample, 1)) sched_yield();
    }
    return NULL;
}
static void *consumer(void *context) {
    Stress *s = context;
    for (unsigned i = 1; i <= s->count; ++i) {
        float sample[2];
        while (!sf_audio_ring_read(s->ring, sample, 1)) sched_yield();
        CHECK(sample[0] == (float)i && sample[1] == -(float)i);
    }
    return NULL;
}
// QA F7: complete 0x5504 wire packets through common-c's real parser, classed queue and
// dispatcher (LC_STEAM_CALLBACK_SELF_TEST seam, harness only).
int LiSteamCallbackSelfTest(ConnListenerSteamHaptic haptic, const unsigned char* const* packets,
                            const int* lengths, int count);
static unsigned char delivered[8][STEAM_HAPTIC_REPORT_MAX];
static int delivered_length[8], deliveries;
static void record_haptic(uint16_t controller, uint8_t length, const uint8_t *report) {
    CHECK(controller == 0 && deliveries < 8);
    delivered_length[deliveries] = length;
    memcpy(delivered[deliveries++], report, STEAM_HAPTIC_REPORT_MAX);
}
/// Header type, controller, declared length, then the full fixed 12-byte report array.
static int haptic_packet(unsigned char packet[2 + 2 + 1 + STEAM_HAPTIC_REPORT_MAX],
                         uint8_t length, const uint8_t *report, unsigned report_bytes) {
    memset(packet, 0, 2 + 2 + 1 + STEAM_HAPTIC_REPORT_MAX);
    packet[0] = 0x04; packet[1] = 0x55;   // 0x5504, little-endian
    packet[4] = length;
    memcpy(packet + 5, report, report_bytes);
    return 2 + 2 + 1 + STEAM_HAPTIC_REPORT_MAX;
}
static void validate_steam_haptic_admission(void) {
    static const uint8_t stop[] = { 0x81, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00 };
    static const uint8_t malformed[] = { 0x81, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0xaa };
    _Alignas(2) unsigned char valid_packet[17], wrong_packet[17], long_packet[17];
    int lengths[3];
    lengths[0] = haptic_packet(valid_packet, 8, stop, sizeof(stop));
    lengths[1] = haptic_packet(wrong_packet, 9, malformed, sizeof(malformed));
    lengths[2] = haptic_packet(long_packet, 13, malformed, sizeof(malformed));
    const unsigned char *valid_then_wrong[] = { valid_packet, wrong_packet };
    deliveries = 0;
    CHECK(LiSteamCallbackSelfTest(record_haptic, valid_then_wrong, lengths, 2) == 1);
    CHECK(deliveries == 1 && delivered_length[0] == 8 && memcmp(delivered[0], stop, sizeof(stop)) == 0);
    const unsigned char *wrong_then_valid[] = { wrong_packet, valid_packet };
    int swapped[] = { lengths[1], lengths[0] };
    deliveries = 0;
    CHECK(LiSteamCallbackSelfTest(record_haptic, wrong_then_valid, swapped, 2) == 1);
    CHECK(deliveries == 1 && delivered_length[0] == 8);
    // A truncated fixed envelope and a declared length above the array are rejected too.
    const unsigned char *valid_then_truncated[] = { valid_packet, wrong_packet };
    int truncated[] = { lengths[0], lengths[1] - 1 };
    deliveries = 0;
    CHECK(LiSteamCallbackSelfTest(record_haptic, valid_then_truncated, truncated, 2) == 1);
    CHECK(deliveries == 1 && delivered_length[0] == 8);
    const unsigned char *valid_then_long[] = { valid_packet, long_packet };
    int long_lengths[] = { lengths[0], lengths[2] };
    deliveries = 0;
    CHECK(LiSteamCallbackSelfTest(record_haptic, valid_then_long, long_lengths, 2) == 1);
    CHECK(deliveries == 1 && delivered_length[0] == 8);
    // Two valid stops for the same side still coalesce to the newest one.
    const unsigned char *valid_twice[] = { valid_packet, valid_packet };
    int twice[] = { lengths[0], lengths[0] };
    deliveries = 0;
    CHECK(LiSteamCallbackSelfTest(record_haptic, valid_twice, twice, 2) == 1);
    CHECK(deliveries == 1);
}
static void progress(const char *stage) {
    fprintf(stderr, "native harness stage: %s\n", stage);
    fflush(stderr);
}

int main(int argc, char **argv) {
    bool local_only = argc == 2 && strcmp(argv[1], "--local-only") == 0;
    if (argc != 1 && !local_only) {
        fputs("Usage: validate [--local-only]\n", stderr);
        return 2;
    }
    progress("steam-haptic-admission");
    validate_steam_haptic_admission();
    progress("frame-ownership");
    for (unsigned scenario = 0; scenario <= 5; ++scenario) {
        unsigned completed = 0, submitted = 0;
        int result = sf_stream_validate_frame_ownership(scenario, &completed, &submitted);
        CHECK(completed == 1 && submitted == (scenario <= 1 ? 1 : 0));
        CHECK(result == (scenario == 0 ? 0 : -1));
    }
    progress("keyboard-wire-codes"); CHECK(sf_stream_validate_keyboard_wire_codes());
    progress("cancel-state-race"); CHECK(sf_stream_validate_cancel_state_race());
    progress("clock-mapping"); CHECK(sf_stream_validate_clock_mapping());
    progress("native-touch"); CHECK(sf_stream_validate_native_touch());
    progress("keyboard-text-chords"); CHECK(sf_stream_validate_keyboard_text_and_chords());
    progress("video-telemetry"); CHECK(sf_stream_validate_video_telemetry());
    progress("event-retirement"); CHECK(sf_stream_validate_event_retirement());
    progress("controller-extensions"); CHECK(sf_stream_validate_controller_extensions());
    progress("pyrowave-sideband"); CHECK(sf_stream_validate_pyrowave_sideband());
    progress("pyrowave-queue-ownership"); CHECK(sf_stream_validate_pyrowave_queue_ownership());
    progress("configuration-permissions");
    CHECK(strstr(sf_stream_launch_query(), "&") != NULL);
    SFStreamConfiguration config = { .address = "localhost", .app_version = "7.1.431.0",
        .video_formats = 0x100, .width = 1920, .height = 1080, .fps = 60, .bitrate_kbps = 20000,
        .has_permissions = true, .permissions = 0, .audio_channels = 2 };
    const uint32_t compressed_profiles[] = {0x100, 0x200, 0x400, 0x800, 0x1000, 0x2000, 0x4000, 0x8000};
    for (unsigned i = 0; i < sizeof(compressed_profiles) / sizeof(compressed_profiles[0]); ++i) {
        config.video_formats = compressed_profiles[i];
        SFStream *profile = sf_stream_create(&config, (SFStreamCallbacks){0}, NULL); CHECK(profile);
        sf_stream_destroy(profile);
    }
    config.video_formats = 0x1; // Unsupported H.264 remains rejected.
    CHECK(!sf_stream_create(&config, (SFStreamCallbacks){0}, NULL));
    config.video_formats = 0x100000; // Unknown formats remain rejected.
    CHECK(!sf_stream_create(&config, (SFStreamCallbacks){0}, NULL));
    config.video_formats = 0x100;
    SFStream *denied = sf_stream_create(&config, (SFStreamCallbacks){0}, NULL); CHECK(denied);
    CHECK(sf_stream_key(denied, 0x8041, true, 0) == -2);
    CHECK(sf_stream_mouse_move(denied, 1, 1) == -2);
    CHECK(sf_stream_controller(denied, 0, 1, 0, 0, 0, 0, 0, 0, 0) == -2);
    CHECK(!sf_stream_controller_available(denied));
    CHECK(sf_stream_controller_arrival(denied, 0, 1, 4, 0x1000, 1) == -2);
    CHECK(sf_stream_controller_touch(denied, 0, 1, 1, 0, 0.5f, 0.5f, 1) == -2);
    sf_stream_destroy(denied);
    config.permissions = 0x800;
    SFStream *mouse_only = sf_stream_create(&config, (SFStreamCallbacks){0}, NULL); CHECK(mouse_only);
    CHECK(sf_stream_key(mouse_only, 0x8041, true, 0) == -2);
    CHECK(sf_stream_mouse_move(mouse_only, 1, 1) == -1); // allowed class, session not started
    sf_stream_destroy(mouse_only);
    progress("audio-ring");
    SFAudioRing *r = sf_audio_ring_create(4, 2); CHECK(r);
    float input[6] = {1,2,3,4,5,6}, out[10];
    CHECK(sf_audio_ring_write(r,input,3)); CHECK(!sf_audio_ring_write(r,input,2));
    CHECK(sf_audio_ring_overruns(r)==2); CHECK(sf_audio_ring_read(r,out,2)==2);
    CHECK(!memcmp(out,input,4*sizeof(float))); CHECK(sf_audio_ring_write(r,input,3));
    CHECK(sf_audio_ring_read(r,out,5)==4);
    float expected[10] = {5,6,1,2,3,4,5,6,0,0}; CHECK(!memcmp(out,expected,sizeof(expected)));
    CHECK(sf_audio_ring_underruns(r)==1);
    CHECK(sf_audio_ring_write(r,input,3)); sf_audio_ring_discard_queued(r);
    CHECK(sf_audio_ring_read(r,out,2)==0); CHECK(out[0]==0 && out[1]==0 && out[2]==0 && out[3]==0);
    sf_audio_ring_destroy(r);
    progress("audio-ring-concurrency");
    Stress s = {.ring = sf_audio_ring_create(128, 2), .count = 100000}; CHECK(s.ring);
    pthread_t p,c; CHECK(!pthread_create(&p,NULL,producer,&s)); CHECK(!pthread_create(&c,NULL,consumer,&s));
    pthread_join(p,NULL); pthread_join(c,NULL); CHECK(sf_audio_ring_queued(s.ring)==0); sf_audio_ring_destroy(s.ring);
    progress("pyrowave-negotiation"); validate_pyrowave_negotiation();
    progress("pyrowave-depacketizer"); validate_pyrowave_depacketizer();
    progress("hdr-snapshot-race"); validate_hdr_snapshot_race();
    if (local_only) {
        // Explicit diagnostic subset: no connection/start/route/probe calls below.
        // Keep it distinct from the full native acceptance result.
        puts("{\"status\":\"PASS\",\"scope\":\"local-only\",\"connection_route_probe_tests\":\"not_run\",\"ownership_scenarios\":6,\"audio_ordered_frames\":100000,\"event_retirements\":1000,\"cancel_state_phases\":20000,\"cancel_state_race_iterations\":100000}");
        return 0;
    }
    progress("route-diagnostics");
    validate_route_diagnostics();
    {
        const unsigned loopback = if_nametoindex("lo0"); CHECK(loopback != 0);
        progress("bound-interface"); validate_bound_interface(loopback);
        progress("bound-stream"); validate_bound_stream(loopback);
        progress("wired-probe"); validate_wired_probe(loopback);
    }
    puts("{\"status\":\"PASS\",\"route_selection_classes_outcomes_truncation_failure_optout\":true,\"route_selection_pending_cancel_late_scope\":true,\"route_wired_first_order_fallback_port_cancel\":true,\"route_ipv4_first_order_fallback\":true,\"bound_interface_tcp_udp_enet_refusal_clear\":true,\"bound_stream_active_released_refused_uninherited\":true,\"wired_probe_reachable_unreachable_scope_cancel\":true,\"video_receive_buffer_measured_query_bind_optout\":true,\"pyrowave_negotiation_sdp_depacketizer_sideband\":true,\"pyrowave_queue_ownership_scenarios\":10,\"video_telemetry_units_windows_concurrency\":true,\"ownership_scenarios\":6,\"audio_ordered_frames\":100000,\"audio_ring_wrap_overflow_silence\":true,\"clock_mapping\":true,\"permission_gates\":true,\"native_touch_admission_wire_lifetime\":true,\"keyboard_text_strokes_rollback_concurrency\":true,\"event_retirements\":1000,\"controller_extensions_callbacks_gates_gyro_release\":true,\"steam_haptic_parser_queue_admission\":true,\"keyboard_wire_codes\":true,\"cancel_state_phases\":20000,\"cancel_state_race_iterations\":100000}");
    return 0;
}
