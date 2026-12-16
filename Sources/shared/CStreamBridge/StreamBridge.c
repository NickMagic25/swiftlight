#include "StreamBridge.h"
#include "AudioOutput.h"
#include "vendor/common-c/src/Limelight.h"
#include <arpa/inet.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <ifaddrs.h>
#include <netdb.h>
#include <sys/socket.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <sys/sockio.h>
#include <unistd.h>
#include <time.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <math.h>
extern uint64_t PltGetMicroseconds(void);
extern _Atomic bool ConnectionInterrupted;
extern uint64_t sf_common_clock_epoch_ns(void);
extern bool sf_common_video_local_address(struct sockaddr_storage*, socklen_t*);
extern void sf_common_video_frame_counts(uint64_t*, uint64_t*);

#define MAX_COMPRESSED_FRAME (32u * 1024u * 1024u)
#define MAX_FRAME_FRAGMENTS 65536u
#define MAX_PYROWAVE_QUEUE_DRAIN 15u
#define MAX_TOUCH_CONTACTS 16u
// Apollo crypto::PERM::input_touch at adc5c5a0bd80831ce495434bb16aee2cd4175fb8.
// Native touch is a distinct permission from mouse (0x800) and pen (0x400).
#define TOUCH_PERMISSION 0x200u
#define ALLOWED_VIDEO_FORMATS (VIDEO_FORMAT_H265 | VIDEO_FORMAT_H265_MAIN10 | \
    VIDEO_FORMAT_H265_REXT8_444 | VIDEO_FORMAT_H265_REXT10_444 | \
    VIDEO_FORMAT_AV1_MAIN8 | VIDEO_FORMAT_AV1_MAIN10 | \
    VIDEO_FORMAT_AV1_HIGH8_444 | VIDEO_FORMAT_AV1_HIGH10_444 | VIDEO_FORMAT_MASK_PYROWAVE)
#define TIMING_WINDOW 1024u
typedef struct { uint64_t samples[TIMING_WINDOW], total_us; unsigned count, next; } TimingWindow;
enum { CREATED, STARTING, STREAMING, STOPPING, STOPPED };
struct SFStream {
    SFStreamConfiguration configuration;
    SFStreamCallbacks callbacks;
    void *context;
    pthread_mutex_t api_mutex;
    // Only bounded arithmetic/copies occur under this lock. The pull worker never
    // acquires api_mutex or calls Swift/common-c while holding telemetry_mutex.
    pthread_mutex_t telemetry_mutex;
    SFVideoTransportStatistics telemetry;
    TimingWindow host_timings, reassembly_timings;
    uint64_t previous_receive_us;
    uint32_t previous_rtp_timestamp;
    // Assigned after successful setup and immutable for this single-use stream.
    // Offered formats do not identify the selected codec; publication is atomic
    // for the video worker and explicit keyframe-request API.
    _Atomic uint32_t negotiated_video_format;
    // State is read under two independent gates, so publication is atomic.
    // api_mutex gates media/input lifetime; active_mutex gates callback identity.
    // Never acquire either gate while holding the other.
    _Atomic int state;
    _Atomic bool cancelled;
    _Atomic bool video_stopping;
    pthread_t video_thread;
    bool video_thread_created;
    uint8_t *frame_buffer;
    SFVideoFragment *frame_fragments;
    SFAudioOutput *audio;
    int (*send_key)(struct SFStream *, uint16_t, char, char, char);
    int (*send_text)(struct SFStream *, const char *, unsigned int);
    uint32_t (*host_features)(struct SFStream *);
    int (*send_touch)(struct SFStream *, uint8_t, uint32_t, float, float, float, float, float, uint16_t);
    // Controller extension senders; the deterministic harness injects spies.
    int (*send_motion)(struct SFStream *, uint8_t, uint8_t, float, float, float);
    int (*send_battery)(struct SFStream *, uint8_t, uint8_t, uint8_t);
    int (*send_steam_attributes)(struct SFStream *, uint8_t, const LI_STEAM_CONTROLLER_ATTRIBUTES *);
    // Accepted contacts and sender/capability access are serialized by api_mutex.
    struct { uint32_t id; bool active; } touch_contacts[MAX_TOUCH_CONTACTS];
    uint16_t held_keys[256];
    bool held_mouse[6];
    uint16_t controller_mask;
    // Controllers that sent a nonzero gyro sample; release sends them a zero sample.
    uint16_t gyro_mask;
    // Leaf lock: never held while acquiring another lock or calling out.
    pthread_mutex_t route_mutex;
    int route_state; // SF_ROUTE_STATE_*
    uint8_t route_wired; // SF_ROUTE_WIRED_*, written and read only on the start thread
    SFRouteDiagnostics route;
    SFBoundInterfaceStatus bound; // guarded by route_mutex
};
// common-c is process-global. Event dispatch and retirement use this gate, so an event
// already in progress completes before its Swift callback context can be released.
static pthread_mutex_t active_mutex = PTHREAD_MUTEX_INITIALIZER;
static SFStream *active_stream;
static void emit(int kind, int a, int b, int c, const char *message) {
    pthread_mutex_lock(&active_mutex);
    SFStream *s = active_stream;
    if (s && s->callbacks.event) s->callbacks.event(s->context, kind, a, b, c, message);
    if (s && atomic_load_explicit(&s->cancelled, memory_order_acquire) && atomic_load_explicit(&s->state, memory_order_acquire) == STARTING)
        LiInterruptConnection();
    pthread_mutex_unlock(&active_mutex);
}
_Static_assert(SF_ROUTE_MAX_PASSES == LI_ROUTE_MAX_PASSES && SF_ROUTE_MAX_CANDIDATES == LI_ROUTE_MAX_CANDIDATES,
               "route diagnostic bounds must match common-c");
// Set only on the thread running sf_stream_start, for that start's listener callbacks.
static _Thread_local SFStream *route_starting_stream;
_Static_assert(SF_RECEIVE_BUFFER_QUERY_FAILED == LI_RECEIVE_BUFFER_QUERY_FAILED, "receive buffer states must match common-c");
_Static_assert(SF_ROUTE_POLICY_WIRED_FIRST == LI_ROUTE_POLICY_WIRED_FIRST && SF_ROUTE_EGRESS_UNKNOWN == LI_ROUTE_EGRESS_UNKNOWN,
               "route policy values must match common-c");
_Static_assert(SF_ROUTE_POLICY_IPV4_FIRST == LI_ROUTE_POLICY_IPV4_FIRST, "route policy values must match common-c");
_Static_assert(SF_INTERFACE_NAME_SIZE == IF_NAMESIZE, "interface names must fit IF_NAMESIZE");
_Static_assert(SF_BOUND_FAILURE_INTERFACE_GONE == LI_BOUND_FAILURE_INTERFACE_GONE &&
               SF_BOUND_FAILURE_INTERFACE_CHANGED == LI_BOUND_FAILURE_INTERFACE_CHANGED &&
               SF_BOUND_FAILURE_OPTION == LI_BOUND_FAILURE_OPTION &&
               SF_BOUND_FAILURE_UNSUPPORTED == LI_BOUND_FAILURE_UNSUPPORTED, "binding failures must match common-c");
#ifdef LC_ROUTE_DIAGNOSTICS_SELF_TEST
static uint8_t (*route_self_test_classifier)(uint32_t index);
void sf_route_self_test_set_interface_classifier(uint8_t (*classify)(uint32_t index)) { route_self_test_classifier = classify; }
#endif
static uint8_t route_interface_class(uint32_t index) {
    if (index == 0) return SF_ROUTE_INTERFACE_UNSCOPED;
#ifdef LC_ROUTE_DIAGNOSTICS_SELF_TEST
    if (route_self_test_classifier) return route_self_test_classifier(index);
#endif
    char name[IF_NAMESIZE];
    if (!if_indextoname(index, name)) return SF_ROUTE_INTERFACE_UNKNOWN;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return SF_ROUTE_INTERFACE_UNKNOWN;
    struct ifreq request; memset(&request, 0, sizeof(request));
    strlcpy(request.ifr_name, name, sizeof(request.ifr_name));
    int result = ioctl(fd, SIOCGIFFUNCTIONALTYPE, &request);
    close(fd);
    if (result != 0) return SF_ROUTE_INTERFACE_UNKNOWN;
    switch (request.ifr_ifru.ifru_functional_type) {
    case IFRTYPE_FUNCTIONAL_WIRED: return SF_ROUTE_INTERFACE_WIRED;
    case IFRTYPE_FUNCTIONAL_WIFI_INFRA: case IFRTYPE_FUNCTIONAL_WIFI_AWDL: return SF_ROUTE_INTERFACE_WIFI;
    case IFRTYPE_FUNCTIONAL_CELLULAR: return SF_ROUTE_INTERFACE_CELLULAR;
    case IFRTYPE_FUNCTIONAL_LOOPBACK: return SF_ROUTE_INTERFACE_LOOPBACK;
    case IFRTYPE_FUNCTIONAL_UNKNOWN: return SF_ROUTE_INTERFACE_UNKNOWN;
    default: return SF_ROUTE_INTERFACE_OTHER;
    }
}
static SFRouteCandidate route_candidate(const LI_ROUTE_CANDIDATE *c) {
    return (SFRouteCandidate){ .family = c->family, .kind = c->kind, .outcome = c->outcome,
        .interface_class = c->family == LI_ROUTE_FAMILY_IPV6 ? route_interface_class(c->scopeIndex) : SF_ROUTE_INTERFACE_UNSCOPED,
        .egress = c->egress <= SF_ROUTE_EGRESS_UNKNOWN ? c->egress : SF_ROUTE_EGRESS_UNKNOWN, .test_order = c->testOrder };
}
// The interface owning a source address the system route picked. A scoped link-local
// source names its interface directly; others must match an assigned address exactly.
static uint32_t route_index_for_local(const struct sockaddr *local) {
    if (local->sa_family == AF_INET6) {
        const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)local;
        if (IN6_IS_ADDR_LINKLOCAL(&v6->sin6_addr)) return v6->sin6_scope_id; // 0 stays unknown
    } else if (local->sa_family != AF_INET) return 0;
    struct ifaddrs *interfaces; uint32_t index = 0;
    if (getifaddrs(&interfaces) != 0) return 0;
    for (struct ifaddrs *i = interfaces; i && !index; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != local->sa_family) continue;
        bool match = local->sa_family == AF_INET
            ? ((const struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr == ((const struct sockaddr_in *)local)->sin_addr.s_addr
            : !memcmp(&((const struct sockaddr_in6 *)i->ifa_addr)->sin6_addr, &((const struct sockaddr_in6 *)local)->sin6_addr, sizeof(struct in6_addr));
        if (match) index = if_nametoindex(i->ifa_name);
    }
    freeifaddrs(interfaces);
    return index;
}
// common-c's LI_ROUTE_EGRESS_CLASSIFIER: runs on the start thread during resolution.
static int route_egress_class(uint32_t scope, const struct sockaddr *local, void *context) {
    (void)context;
    uint32_t index = scope ? scope : local ? route_index_for_local(local) : 0;
    switch (index ? route_interface_class(index) : SF_ROUTE_INTERFACE_UNKNOWN) {
    case SF_ROUTE_INTERFACE_WIRED: return LI_ROUTE_EGRESS_WIRED;
    case SF_ROUTE_INTERFACE_UNSCOPED: case SF_ROUTE_INTERFACE_UNKNOWN: return LI_ROUTE_EGRESS_UNKNOWN;
    default: return LI_ROUTE_EGRESS_OTHER;
    }
}
// Present when an up, running interface holding an IPv4/IPv6 address classifies as wired.
static uint8_t route_wired_interface(void) {
    struct ifaddrs *interfaces; uint8_t state = SF_ROUTE_WIRED_ABSENT;
    if (getifaddrs(&interfaces) != 0) return SF_ROUTE_WIRED_NOT_EVALUATED;
    for (struct ifaddrs *i = interfaces; i && state != SF_ROUTE_WIRED_PRESENT; i = i->ifa_next) {
        if (!i->ifa_addr || (i->ifa_addr->sa_family != AF_INET && i->ifa_addr->sa_family != AF_INET6)) continue;
        if ((i->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING)) continue;
        uint32_t index = if_nametoindex(i->ifa_name);
        if (index && route_interface_class(index) == SF_ROUTE_INTERFACE_WIRED) state = SF_ROUTE_WIRED_PRESENT;
    }
    freeifaddrs(interfaces);
    return state;
}
// --- Wired reachability probe (see StreamBridge.h) ---
struct SFProbeCancel { _Atomic bool signalled; };
SFProbeCancel *sf_probe_cancel_create(void) { return calloc(1, sizeof(SFProbeCancel)); }
void sf_probe_cancel_signal(SFProbeCancel *cancel) { if (cancel) atomic_store_explicit(&cancel->signalled, true, memory_order_release); }
void sf_probe_cancel_destroy(SFProbeCancel *cancel) { free(cancel); }
static bool probe_cancelled(SFProbeCancel *cancel) {
    return cancel && atomic_load_explicit(&cancel->signalled, memory_order_acquire);
}
enum { PROBE_INTERFACES = 8, PROBE_ADDRESSES = 8, PROBE_ATTEMPTS = 16 };
typedef struct { uint32_t index; char name[IF_NAMESIZE]; bool ipv4, ipv6; } ProbeInterface;
// Up, running interfaces classified wired, with the address families each holds.
static unsigned probe_wired_interfaces(ProbeInterface *out, unsigned *found) {
    struct ifaddrs *interfaces; unsigned count = 0; *found = 0;
    if (getifaddrs(&interfaces) != 0) return 0;
    for (struct ifaddrs *i = interfaces; i; i = i->ifa_next) {
        if (!i->ifa_addr || (i->ifa_addr->sa_family != AF_INET && i->ifa_addr->sa_family != AF_INET6)) continue;
        if ((i->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING)) continue;
        uint32_t index = if_nametoindex(i->ifa_name);
        if (!index || route_interface_class(index) != SF_ROUTE_INTERFACE_WIRED) continue;
        unsigned slot = 0;
        while (slot < count && out[slot].index != index) slot++;
        if (slot == count) {
            if (*found < UINT8_MAX) ++*found;
            if (count == PROBE_INTERFACES) continue;
            memset(&out[slot], 0, sizeof(out[slot])); out[slot].index = index;
            strlcpy(out[slot].name, i->ifa_name, sizeof(out[slot].name)); count++;
        }
        if (i->ifa_addr->sa_family == AF_INET) out[slot].ipv4 = true; else out[slot].ipv6 = true;
    }
    freeifaddrs(interfaces);
    return count;
}
typedef struct { int fd; unsigned address, interface; bool done, connected; } ProbeAttempt;
static int probe_connect(const struct addrinfo *a, uint16_t port, uint32_t index, bool *done, bool *connected) {
    *done = false; *connected = false;
    int fd = socket(a->ai_family, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return -1;
    int on = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
    int option = (int)index;
    int bound = a->ai_family == AF_INET6 ? setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &option, sizeof(option))
                                         : setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &option, sizeof(option));
    int flags = fcntl(fd, F_GETFL, 0);
    if (bound != 0 || flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) { close(fd); return -1; }
    struct sockaddr_storage target; memset(&target, 0, sizeof(target));
    memcpy(&target, a->ai_addr, a->ai_addrlen);
    if (a->ai_family == AF_INET6) ((struct sockaddr_in6 *)&target)->sin6_port = htons(port);
    else ((struct sockaddr_in *)&target)->sin_port = htons(port);
    if (connect(fd, (struct sockaddr *)&target, a->ai_addrlen) == 0) { *done = true; *connected = true; }
    else if (errno != EINPROGRESS) *done = true;
    return fd;
}
void sf_wired_route_probe(const char *host, uint16_t port, int timeout_ms, SFProbeCancel *cancel, SFWiredProbe *result) {
    if (!result) return;
    memset(result, 0, sizeof(*result));
    result->result = SF_WIRED_PROBE_INVALID;
    if (!host || !host[0] || !port || timeout_ms <= 0) return;
    ProbeInterface interfaces[PROBE_INTERFACES]; unsigned found;
    unsigned interface_count = probe_wired_interfaces(interfaces, &found);
    result->wired_interfaces = (uint8_t)found;
    if (!interface_count) { result->result = SF_WIRED_PROBE_NO_INTERFACE; return; }
    if (probe_cancelled(cancel)) { result->result = SF_WIRED_PROBE_CANCELLED; return; }
    struct addrinfo hints, *list = NULL; memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM; hints.ai_protocol = IPPROTO_TCP;
    if (getaddrinfo(host, NULL, &hints, &list) != 0 || !list) {
        if (list) freeaddrinfo(list);
        result->result = probe_cancelled(cancel) ? SF_WIRED_PROBE_CANCELLED : SF_WIRED_PROBE_RESOLVE_FAILED; return;
    }
    const struct addrinfo *addresses[PROBE_ADDRESSES]; unsigned address_count = 0;
    for (const struct addrinfo *a = list; a && address_count < PROBE_ADDRESSES; a = a->ai_next) {
        if (a->ai_family != AF_INET && a->ai_family != AF_INET6) continue;
        bool duplicate = false;
        for (unsigned i = 0; i < address_count && !duplicate; i++)
            duplicate = addresses[i]->ai_addrlen == a->ai_addrlen && !memcmp(addresses[i]->ai_addr, a->ai_addr, a->ai_addrlen);
        if (!duplicate) addresses[address_count++] = a;
    }
    ProbeAttempt attempts[PROBE_ATTEMPTS]; unsigned attempt_count = 0;
    for (unsigned a = 0; a < address_count; a++) {
        const struct addrinfo *address = addresses[a];
        uint32_t scope = address->ai_family == AF_INET6 ? ((const struct sockaddr_in6 *)address->ai_addr)->sin6_scope_id : 0;
        for (unsigned i = 0; i < interface_count && attempt_count < PROBE_ATTEMPTS; i++) {
            if (scope ? interfaces[i].index != scope
                      : address->ai_family == AF_INET ? !interfaces[i].ipv4 : !interfaces[i].ipv6) continue;
            ProbeAttempt *attempt = &attempts[attempt_count];
            attempt->address = a; attempt->interface = i;
            attempt->fd = probe_connect(address, port, interfaces[i].index, &attempt->done, &attempt->connected);
            if (attempt->fd < 0) continue;
            attempt_count++;
        }
    }
    result->attempts = (uint8_t)attempt_count;
    uint64_t deadline = PltGetMicroseconds() + (uint64_t)timeout_ms * 1000;
    bool cancelled = false;
    for (;;) {
        struct pollfd fds[PROBE_ATTEMPTS]; unsigned waiting[PROBE_ATTEMPTS], pending = 0;
        for (unsigned i = 0; i < attempt_count; i++) if (!attempts[i].done) {
            fds[pending] = (struct pollfd){ .fd = attempts[i].fd, .events = POLLOUT }; waiting[pending++] = i;
        }
        if (!pending) break;
        if (probe_cancelled(cancel)) { cancelled = true; break; }
        uint64_t now = PltGetMicroseconds();
        if (now >= deadline) break;
        uint64_t remaining_ms = (deadline - now + 999) / 1000;
        int slice = remaining_ms < 50 ? (int)remaining_ms : 50; // re-check cancellation
        if (poll(fds, pending, slice) < 0 && errno != EINTR) break;
        for (unsigned p = 0; p < pending; p++) {
            if (!fds[p].revents) continue;
            ProbeAttempt *attempt = &attempts[waiting[p]];
            int error = 0; socklen_t length = sizeof(error);
            attempt->done = true;
            attempt->connected = getsockopt(attempt->fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0;
        }
    }
    // Attempt order is resolver order, then interface order: keep the first route per address.
    for (unsigned i = 0; i < attempt_count; i++) {
        ProbeAttempt *attempt = &attempts[i];
        close(attempt->fd);
        if (cancelled || !attempt->connected || result->routes == SF_WIRED_ROUTE_MAX) continue;
        bool listed = false;
        for (unsigned j = 0; j < i && !listed; j++) listed = attempts[j].connected && attempts[j].address == attempt->address;
        if (listed) continue;
        const struct addrinfo *address = addresses[attempt->address];
        SFWiredRoute *route = &result->routes_found[result->routes];
        if (getnameinfo(address->ai_addr, address->ai_addrlen, route->address, sizeof(route->address),
                        NULL, 0, NI_NUMERICHOST) != 0) continue;
        strlcpy(route->interface_name, interfaces[attempt->interface].name, sizeof(route->interface_name));
        route->interface_index = interfaces[attempt->interface].index;
        route->family = address->ai_family == AF_INET6 ? 6 : 4;
        result->routes++;
    }
    freeaddrinfo(list);
    result->result = cancelled ? SF_WIRED_PROBE_CANCELLED : result->routes ? SF_WIRED_PROBE_REACHABLE : SF_WIRED_PROBE_UNREACHABLE;
}
// Runs on the start thread: during a listener callback or after common-c returns.
// The scope index is classified here and never leaves this function.
static void route_capture(SFStream *s) {
    if (!s || !s->configuration.route_diagnostics) return;
    LI_ROUTE_DIAGNOSTICS raw;
    if (!LiGetRouteDiagnostics(&raw)) return;
    SFRouteDiagnostics out; memset(&out, 0, sizeof(out));
    out.input_kind = raw.inputKind; out.stage = raw.stage; out.pass_total = raw.passTotal;
    out.passes_recorded = raw.passesRecorded <= SF_ROUTE_MAX_PASSES ? raw.passesRecorded : SF_ROUTE_MAX_PASSES;
    for (unsigned p = 0; p < out.passes_recorded; ++p) {
        const LI_ROUTE_PASS *from = &raw.passes[p]; SFRoutePass *to = &out.passes[p];
        to->port_category = from->portCategory; to->requested_family = from->requestedFamily; to->result = from->result;
        to->candidate_total = from->candidateTotal; to->selected_position = from->selectedPosition;
        to->policy = from->policy;
        to->candidates_recorded = from->candidatesRecorded <= SF_ROUTE_MAX_CANDIDATES ? from->candidatesRecorded : SF_ROUTE_MAX_CANDIDATES;
        for (unsigned c = 0; c < to->candidates_recorded; ++c) to->candidates[c] = route_candidate(&from->candidates[c]);
    }
    out.selected_available = raw.selectedAvailable;
    if (raw.selectedAvailable) out.selected = route_candidate(&raw.selected);
    out.wired_interface = s->route_wired;
    const LI_RECEIVE_BUFFER *buffer = &raw.videoReceiveBuffer;
    out.video_receive_buffer = (SFReceiveBuffer){ .state = buffer->state,
        .accepted = buffer->accepted, .requested = buffer->requested, .accepted_size = buffer->acceptedSize, .granted = buffer->granted };
    pthread_mutex_lock(&s->route_mutex); s->route = out; s->route_state = SF_ROUTE_STATE_CAPTURED; pthread_mutex_unlock(&s->route_mutex);
}
static void route_set_state(SFStream *s, int from, int to) {
    pthread_mutex_lock(&s->route_mutex);
    if (s->route_state == from) s->route_state = to;
    pthread_mutex_unlock(&s->route_mutex);
}
// Copies common-c's binding status for this stream. Call only while this stream owns
// the binding: after its start returns, or after its LiStopConnection returns.
static void bound_capture(SFStream *s, uint8_t state) {
    SFBoundInterfaceStatus out; memset(&out, 0, sizeof(out)); out.state = state;
    if (state == SF_BOUND_ACTIVE) {
        LI_BOUND_INTERFACE_STATUS raw; LiGetBoundInterfaceStatus(&raw);
        out.tcp_sockets = raw.tcpSockets; out.udp_sockets = raw.udpSockets; out.enet_sockets = raw.enetSockets;
        out.failures = raw.failures; out.first_failure = raw.firstFailure <= SF_BOUND_FAILURE_UNSUPPORTED ? raw.firstFailure : SF_BOUND_FAILURE_OPTION;
    }
    pthread_mutex_lock(&s->route_mutex); s->bound = out; pthread_mutex_unlock(&s->route_mutex);
}
void sf_stream_bound_interface_status(SFStream *s, SFBoundInterfaceStatus *status) {
    pthread_mutex_lock(&s->route_mutex); *status = s->bound; pthread_mutex_unlock(&s->route_mutex);
}
int sf_stream_route_diagnostics(SFStream *s, SFRouteDiagnostics *d) {
    memset(d, 0, sizeof(*d));
    pthread_mutex_lock(&s->route_mutex);
    int state = s->route_state;
    if (state == SF_ROUTE_STATE_CAPTURED) *d = s->route;
    pthread_mutex_unlock(&s->route_mutex);
    return state;
}
static void stage_start(int stage) { emit(SF_STAGE, stage, 0, 0, LiGetStageName(stage)); }
// Capture before emitting: the app may finalize its report as soon as it sees the failure.
static void stage_fail(int stage, int error) { route_capture(route_starting_stream); emit(SF_FAILED, stage, error, 0, LiGetStageName(stage)); }
static void started(void) { emit(SF_STARTED, 0, 0, 0, NULL); }
static void terminated(int error) { emit(SF_TERMINATED, error, 0, 0, NULL); }
static void quality(int status) { emit(SF_QUALITY, status, 0, 0, NULL); }
static void hdr(bool enabled) { emit(SF_HDR, enabled, 0, 0, NULL); }
static void rumble(unsigned short index, unsigned short low, unsigned short high) { emit(SF_RUMBLE, index, low, high, NULL); }
static void rumble_triggers(uint16_t index, uint16_t left, uint16_t right) { emit(SF_RUMBLE_TRIGGERS, index, left, right, NULL); }
static void motion_state(uint16_t index, uint8_t type, uint16_t rate) { emit(SF_MOTION_STATE, index, type, rate, NULL); }
static void emit_payload(int kind, int controller, int command, const uint8_t *bytes, size_t length) {
    pthread_mutex_lock(&active_mutex);
    SFStream *s = active_stream;
    if (s && s->callbacks.payload) s->callbacks.payload(s->context, kind, controller, command, bytes, length);
    pthread_mutex_unlock(&active_mutex);
}
// common-c validated both: haptic length 2...STEAM_HAPTIC_REPORT_MAX, settings count bounded per command.
static void steam_haptic(uint16_t index, uint8_t length, const uint8_t *report) {
    emit_payload(SF_STEAM_HAPTIC, index, report[0], report, length);
}
static void steam_settings(uint16_t index, uint8_t command, uint8_t count, const uint8_t *triples) {
    emit_payload(SF_STEAM_SETTINGS, index, command, triples, (size_t)count * 3);
}
static void controller_led(uint16_t index, uint8_t r, uint8_t g, uint8_t b) {
    emit(SF_CONTROLLER_LED, index, (r << 16) | (g << 8) | b, 0, NULL);
}
// common-c delivers both fixed DS_EFFECT_PAYLOAD_SIZE arrays; they are copied in wire order.
static void adaptive_triggers(uint16_t index, uint8_t flags, uint8_t type_left, uint8_t type_right,
                              uint8_t *left, uint8_t *right) {
    uint8_t bytes[2 + 2 * DS_EFFECT_PAYLOAD_SIZE];
    bytes[0] = type_left; memcpy(bytes + 1, left, DS_EFFECT_PAYLOAD_SIZE);
    bytes[1 + DS_EFFECT_PAYLOAD_SIZE] = type_right; memcpy(bytes + 2 + DS_EFFECT_PAYLOAD_SIZE, right, DS_EFFECT_PAYLOAD_SIZE);
    emit_payload(SF_ADAPTIVE_TRIGGERS, index, flags, bytes, sizeof bytes);
}
static void log_message(const char *format, ...) { (void)format; /* Do not leak address/key-bearing RTSP logs. */ }

// Selection and consumption are shared by the real worker and deterministic harness.
// Every successful Wait/Poll acquisition reaches exactly one completion.
typedef void (*CompleteFrame)(void *handle, int status);
typedef bool (*PollFrame)(void *context, VIDEO_FRAME_HANDLE *handle, PDECODE_UNIT *unit);
static bool uses_pyrowave(const SFStream *s) {
    return (atomic_load_explicit(&s->negotiated_video_format, memory_order_acquire) & VIDEO_FORMAT_MASK_PYROWAVE) != 0;
}
static void record_timing(TimingWindow *window, uint64_t us) {
    if (window->count == TIMING_WINDOW) window->total_us -= window->samples[window->next];
    else ++window->count;
    window->samples[window->next] = us; window->total_us += us;
    window->next = (window->next + 1) % TIMING_WINDOW;
}
static SFTimingSummary timing_snapshot(const TimingWindow *window) {
    SFTimingSummary value = { .sample_count = window->count, .total_us = window->total_us };
    for (unsigned i = 0; i < window->count; ++i) {
        uint64_t us = window->samples[i];
        if (!i || us < value.minimum_us) value.minimum_us = us;
        if (!i || us > value.maximum_us) value.maximum_us = us;
    }
    return value;
}
static void record_video_telemetry(SFStream *s, const DECODE_UNIT *du) {
    if (!du) return;
    uint64_t receive_ns = du->receiveTimeUs ? sf_common_clock_epoch_ns() + du->receiveTimeUs * 1000 : 0;
    pthread_mutex_lock(&s->telemetry_mutex);
    SFVideoTransportStatistics *v = &s->telemetry;
    ++v->acquired_frames;
    if (du->fullLength > 0 && (unsigned)du->fullLength <= MAX_COMPRESSED_FRAME) v->acquired_bytes += du->fullLength;
    if (receive_ns) {
        if (!v->first_receive_uptime_ns) v->first_receive_uptime_ns = receive_ns;
        if (receive_ns > v->last_receive_uptime_ns) v->last_receive_uptime_ns = receive_ns;
    }
    if (du->frameHostProcessingLatency) record_timing(&s->host_timings, (uint64_t)du->frameHostProcessingLatency * 100);
    if (du->receiveTimeUs && du->enqueueTimeUs >= du->receiveTimeUs)
        record_timing(&s->reassembly_timings, du->enqueueTimeUs - du->receiveTimeUs);
    uint32_t rtp_delta = du->rtpTimestamp - s->previous_rtp_timestamp;
    if (s->previous_receive_us && du->receiveTimeUs > s->previous_receive_us && rtp_delta && rtp_delta < 0x80000000u) {
        // RFC 3550-style EWMA, using first-packet arrival per complete decode unit.
        // Variation also includes host capture/encode pacing, not just the network.
        double variation_us = fabs((double)(du->receiveTimeUs - s->previous_receive_us) - (double)rtp_delta * 1000000.0 / 90000.0);
        v->frame_arrival_jitter_us += (variation_us - v->frame_arrival_jitter_us) / 16.0;
        ++v->frame_arrival_sample_count;
    }
    s->previous_receive_us = du->receiveTimeUs;
    s->previous_rtp_timestamp = du->rtpTimestamp;
    pthread_mutex_unlock(&s->telemetry_mutex);
}
static SFVideoTransportStatistics video_telemetry_snapshot(SFStream *s) {
    pthread_mutex_lock(&s->telemetry_mutex);
    SFVideoTransportStatistics value = s->telemetry;
    value.host_processing_latency = timing_snapshot(&s->host_timings);
    value.reassembly_time = timing_snapshot(&s->reassembly_timings);
    pthread_mutex_unlock(&s->telemetry_mutex);
    return value;
}
static SFHDRMetadata hdr_metadata_value(const SS_HDR_METADATA *metadata) {
    return (SFHDRMetadata) { .red_x = metadata->displayPrimaries[0].x, .red_y = metadata->displayPrimaries[0].y,
        .green_x = metadata->displayPrimaries[1].x, .green_y = metadata->displayPrimaries[1].y,
        .blue_x = metadata->displayPrimaries[2].x, .blue_y = metadata->displayPrimaries[2].y,
        .white_x = metadata->whitePoint.x, .white_y = metadata->whitePoint.y,
        .max_display_luminance = metadata->maxDisplayLuminance, .min_display_luminance = metadata->minDisplayLuminance,
        .max_content_light_level = metadata->maxContentLightLevel, .max_frame_average_light_level = metadata->maxFrameAverageLightLevel,
        .max_full_frame_luminance = metadata->maxFullFrameLuminance };
}
static int consume_frame(SFStream *s, VIDEO_FRAME_HANDLE handle, PDECODE_UNIT du, CompleteFrame complete) {
    int result = DR_NEED_IDR;
    record_video_telemetry(s, du);
    if (!atomic_load_explicit(&s->video_stopping, memory_order_acquire) && du &&
        du->fullLength > 0 && (unsigned)du->fullLength <= MAX_COMPRESSED_FRAME) {
        size_t copied = 0;
        PLENTRY entry = du->bufferList;
        unsigned entries = 0;
        bool pyrowave = uses_pyrowave(s);
        while (entry && entries < MAX_FRAME_FRAGMENTS) {
            if (!entry->data || entry->length <= 0 || (size_t)entry->length > (size_t)du->fullLength - copied) break;
            if (pyrowave) {
                if (!s->frame_fragments || (entry->bufferType != BUFFER_TYPE_PICDATA &&
                    entry->bufferType != BUFFER_TYPE_LOST && entry->bufferType != BUFFER_TYPE_RECORD_START)) break;
                s->frame_fragments[entries] = (SFVideoFragment) { .offset = (uint32_t)copied, .length = (uint32_t)entry->length,
                    .kind = entry->bufferType == BUFFER_TYPE_LOST ? SF_VIDEO_FRAGMENT_LOST :
                        entry->bufferType == BUFFER_TYPE_RECORD_START ? SF_VIDEO_FRAGMENT_RECORD_START : SF_VIDEO_FRAGMENT_DATA };
            }
            if (entry->bufferType == BUFFER_TYPE_LOST) memset(s->frame_buffer + copied, 0, (size_t)entry->length);
            else memcpy(s->frame_buffer + copied, entry->data, (size_t)entry->length);
            copied += (size_t)entry->length;
            ++entries;
            entry = entry->next;
        }
        if (!entry && copied == (size_t)du->fullLength && s->callbacks.video) {
            SFVideoFrame frame = { .bytes = s->frame_buffer, .length = copied,
                .frame_id = (uint32_t)du->frameNumber, .receive_time_us = du->receiveTimeUs,
                .enqueue_time_us = du->enqueueTimeUs, .presentation_time_us = du->presentationTimeUs,
                .rtp_timestamp = du->rtpTimestamp,
                .receive_uptime_ns = du->receiveTimeUs ? sf_common_clock_epoch_ns() + du->receiveTimeUs * 1000 : 0,
                .enqueue_uptime_ns = du->enqueueTimeUs ? sf_common_clock_epoch_ns() + du->enqueueTimeUs * 1000 : 0,
                .last_required_packet_uptime_ns = du->lastRequiredPacketReceiveTimeUs ?
                    sf_common_clock_epoch_ns() + du->lastRequiredPacketReceiveTimeUs * 1000 : 0,
                .fec_ready_uptime_ns = du->fecReadyTimeUs ? sf_common_clock_epoch_ns() + du->fecReadyTimeUs * 1000 : 0,
                .queue_offer_uptime_ns = du->queueOfferTimeUs ? sf_common_clock_epoch_ns() + du->queueOfferTimeUs * 1000 : 0,
                .payload_bytes = copied, .transport_partial = du->transportPartial,
                .host_processing_latency_tenths_ms = du->frameHostProcessingLatency,
                .is_idr = du->frameType == FRAME_TYPE_IDR,
                .pyrowave_fragments = pyrowave ? s->frame_fragments : NULL,
                .pyrowave_fragment_count = pyrowave ? entries : 0,
                .pyrowave_critical_packets = pyrowave ? du->pyrowaveCriticalPackets : 0,
                .hdr_active = du->hdrActive, .hdr_metadata_valid = du->hdrMetadataValid,
                .hdr_metadata = hdr_metadata_value(&du->hdrMetadata) };
            frame.transport_handoff_uptime_ns = sf_common_clock_epoch_ns() + PltGetMicroseconds() * 1000;
            result = s->callbacks.video(s->context, &frame) == DR_OK ? DR_OK : DR_NEED_IDR;
        }
    }
    complete(handle, result);
    return result;
}
static bool poll_video_frame(void *context, VIDEO_FRAME_HANDLE *handle, PDECODE_UNIT *unit) {
    (void)context;
    return LiPollNextVideoFrame(handle, unit);
}
static void select_newest_pyrowave_frame(SFStream *s, VIDEO_FRAME_HANDLE *handle, PDECODE_UNIT *unit,
                                         PollFrame poll, void *context, CompleteFrame complete) {
    if (!uses_pyrowave(s)) return;
    // Every PyroWave AU includes its own sequence header. The decoder validates
    // that header and clears codec state before each frame, including the first.
    // Only frames still owned by common-c may be replaced; admitted work keeps
    // its terminal completion. HEVC/AV1 reference AUs must stay in FIFO order.
    // Bound the drain even if reception keeps replenishing the 15-frame queue.
    for (unsigned i = 0; i < MAX_PYROWAVE_QUEUE_DRAIN &&
            !atomic_load_explicit(&s->video_stopping, memory_order_acquire); ++i) {
        VIDEO_FRAME_HANDLE newer_handle;
        PDECODE_UNIT newer_unit;
        if (!poll(context, &newer_handle, &newer_unit)) break;
        record_video_telemetry(s, *unit);
        pthread_mutex_lock(&s->telemetry_mutex);
        ++s->telemetry.compressed_stale_skips;
        pthread_mutex_unlock(&s->telemetry_mutex);
        // Local replacement is not network loss and needs no decoder refresh.
        complete(*handle, DR_OK);
        *handle = newer_handle;
        *unit = newer_unit;
    }
}
static void *video_worker(void *context) {
    SFStream *s = context;
    pthread_setname_np("Swiftlight video admission");
    while (!atomic_load_explicit(&s->video_stopping, memory_order_acquire)) {
        VIDEO_FRAME_HANDLE handle; PDECODE_UNIT du;
        if (!LiWaitForNextVideoFrame(&handle, &du)) break;
        select_newest_pyrowave_frame(s, &handle, &du, poll_video_frame, NULL, LiCompleteVideoFrame);
        consume_frame(s, handle, du, LiCompleteVideoFrame);
    }
    return NULL;
}
static int video_setup(int format, int width, int height, int fps, void *context, int flags) {
    (void)flags;
    SFStream *s = context;
    const unsigned allowed = ALLOWED_VIDEO_FORMATS;
    if (!(format & allowed) || (format & ~allowed) || !s->callbacks.setup) return -1;
    SFVideoDescription description = { .format = (uint32_t)format, .width = width, .height = height, .fps = fps };
    int result = s->callbacks.setup(s->context, &description);
    if (!result) atomic_store_explicit(&s->negotiated_video_format, (uint32_t)format, memory_order_release);
    return result;
}
static void video_start(void) {
    SFStream *s = active_stream; // lifecycle owns this pointer until common-c joins callbacks
    atomic_store(&s->video_stopping, false);
    int result = pthread_create(&s->video_thread, NULL, video_worker, s);
    s->video_thread_created = result == 0;
    if (result) { atomic_store(&s->video_stopping, true); emit(SF_FAILED, 0, result, 0, "video worker"); LiInterruptConnection(); }
}
static void video_stop(void) {
    SFStream *s = active_stream;
    atomic_store_explicit(&s->video_stopping, true, memory_order_release);
    LiWakeWaitForVideoFrame();
    if (s->video_thread_created) { pthread_join(s->video_thread, NULL); s->video_thread_created = false; }
}
static void video_cleanup(void) { }
static void audio_failure(void *context, int error) { (void)context; emit(SF_AUDIO_ERROR, error, 0, 0, NULL); }
static int audio_init(int configuration, OPUS_MULTISTREAM_CONFIGURATION *const opus, void *context, int flags) {
    (void)flags;
    SFStream *s = context; int error;
    if (!opus || configuration != sf_stream_audio_configuration(s->configuration.audio_channels) ||
        opus->channelCount != s->configuration.audio_channels) return -1;
    s->audio = sf_audio_create(opus, s->configuration.spatial_audio, &error, audio_failure, s);
    return s->audio ? 0 : error;
}
static void audio_start(void) {
    int error = sf_audio_start(active_stream->audio);
    if (error) emit(SF_AUDIO_ERROR, error, 0, 0, NULL);
}
static void audio_stop(void) { sf_audio_stop(active_stream->audio); }
static void audio_cleanup(void) { sf_audio_destroy(active_stream->audio); active_stream->audio = NULL; }
static void audio_decode(char *data, int length) { sf_audio_decode(active_stream->audio, (unsigned char *)data, length); }
static int send_key_common(SFStream *s, uint16_t key, char action, char modifiers, char flags) {
    (void)s; return LiSendKeyboardEvent2((short)key, action, modifiers, flags);
}
static int send_text_common(SFStream *s, const char *text, unsigned int length) {
    (void)s; return LiSendUtf8TextEvent(text, length);
}
static uint32_t host_features_common(SFStream *s) { (void)s; return LiGetHostFeatureFlags(); }
static int send_motion_common(SFStream *s, uint8_t index, uint8_t type, float x, float y, float z) {
    (void)s; return LiSendControllerMotionEvent(index, type, x, y, z);
}
static int send_battery_common(SFStream *s, uint8_t index, uint8_t state, uint8_t percent) {
    (void)s; return LiSendControllerBatteryEvent(index, state, percent);
}
static int send_steam_attributes_common(SFStream *s, uint8_t index, const LI_STEAM_CONTROLLER_ATTRIBUTES *a) {
    (void)s; return LiSendSteamControllerAttributesEvent(index, a);
}
static int send_touch_common(SFStream *s, uint8_t event, uint32_t id, float x, float y, float pressure,
                             float major, float minor, uint16_t rotation) {
    (void)s; return LiSendTouchEvent(event, id, x, y, pressure, major, minor, rotation);
}
static char *copy_string(const char *s) { return s ? strdup(s) : NULL; }
int sf_stream_audio_configuration(int channels) {
    switch (channels) {
        case 2: return AUDIO_CONFIGURATION_STEREO;
        case 6: return AUDIO_CONFIGURATION_51_SURROUND;
        case 8: return AUDIO_CONFIGURATION_71_SURROUND;
        default: return 0;
    }
}
uint32_t sf_stream_surround_audio_info(int channels) {
    int configuration = sf_stream_audio_configuration(channels);
    return configuration ? (uint32_t)SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(configuration) : 0;
}
SFStream *sf_stream_create(const SFStreamConfiguration *c, SFStreamCallbacks callbacks, void *context) {
    const unsigned allowed = ALLOWED_VIDEO_FORMATS;
    int maximum_bitrate = c && (c->video_formats & VIDEO_FORMAT_MASK_PYROWAVE) ? 10000000 : 500000;
    if (!c || !c->address || !c->app_version || !c->video_formats || (c->video_formats & ~allowed) ||
        c->width < 16 || c->width > 16384 || c->height < 16 || c->height > 16384 ||
        c->fps < 1 || c->fps > 1000 || c->bitrate_kbps < 500 || c->bitrate_kbps > maximum_bitrate ||
        !sf_stream_audio_configuration(c->audio_channels) || (c->spatial_audio && c->audio_channels == 2) ||
        c->route_policy > SF_ROUTE_POLICY_IPV4_FIRST ||
        (c->bound_interface_index && (!c->bound_interface_name[0] ||
            strnlen(c->bound_interface_name, SF_INTERFACE_NAME_SIZE) == SF_INTERFACE_NAME_SIZE))) return NULL;
    SFStream *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    pthread_mutex_init(&s->api_mutex, NULL);
    pthread_mutex_init(&s->telemetry_mutex, NULL);
    pthread_mutex_init(&s->route_mutex, NULL);
    s->configuration = *c;
    s->configuration.address = copy_string(c->address); s->configuration.app_version = copy_string(c->app_version);
    s->configuration.gfe_version = copy_string(c->gfe_version); s->configuration.rtsp_url = copy_string(c->rtsp_url);
    s->callbacks = callbacks; s->context = context; s->send_key = send_key_common;
    s->send_text = send_text_common;
    s->host_features = host_features_common; s->send_touch = send_touch_common;
    s->send_motion = send_motion_common; s->send_battery = send_battery_common;
    s->send_steam_attributes = send_steam_attributes_common;
    s->frame_buffer = malloc(MAX_COMPRESSED_FRAME);
    if (c->video_formats & VIDEO_FORMAT_MASK_PYROWAVE) s->frame_fragments = malloc(MAX_FRAME_FRAGMENTS * sizeof(*s->frame_fragments));
    if (!s->configuration.address || !s->configuration.app_version || !s->frame_buffer ||
        ((c->video_formats & VIDEO_FORMAT_MASK_PYROWAVE) && !s->frame_fragments)) { sf_stream_destroy(s); return NULL; }
    return s;
}
int sf_stream_start(SFStream *s) {
    pthread_mutex_lock(&active_mutex);
    if (active_stream || atomic_load_explicit(&s->state, memory_order_acquire) != CREATED) { pthread_mutex_unlock(&active_mutex); return -20001; }
    if (atomic_load(&s->cancelled)) { atomic_store_explicit(&s->state, STOPPED, memory_order_release); pthread_mutex_unlock(&active_mutex); return -20002; }
    active_stream = s; atomic_store_explicit(&s->state, STARTING, memory_order_release);
    pthread_mutex_unlock(&active_mutex);
    // The binding belongs to this start from here until its connection can no longer
    // create or use a socket: cleared after a failed start returns, or in sf_stream_stop
    // after LiStopConnection joins every worker. No other stream can start meanwhile.
    bool bound = s->configuration.bound_interface_index != 0;
    if (bound && LiSetBoundInterface(s->configuration.bound_interface_index, s->configuration.bound_interface_name) != 0) {
        // The interface no longer has this name and index: never fall back to an unbound start.
        bound_capture(s, SF_BOUND_REFUSED);
        atomic_store_explicit(&s->state, STOPPED, memory_order_release);
        pthread_mutex_lock(&active_mutex); active_stream = NULL; pthread_mutex_unlock(&active_mutex);
        return -20005;
    }
    SERVER_INFORMATION server; LiInitializeServerInformation(&server);
    server.address = s->configuration.address; server.serverInfoAppVersion = s->configuration.app_version;
    server.serverInfoGfeVersion = s->configuration.gfe_version; server.rtspSessionUrl = s->configuration.rtsp_url;
    server.serverCodecModeSupport = (int)s->configuration.server_codec_support;
    STREAM_CONFIGURATION config; LiInitializeStreamConfiguration(&config);
    config.width = s->configuration.width; config.height = s->configuration.height; config.fps = s->configuration.fps;
    config.bitrate = s->configuration.bitrate_kbps; config.packetSize = 1392;
    config.streamingRemotely = STREAM_CFG_AUTO;
    config.audioConfiguration = sf_stream_audio_configuration(s->configuration.audio_channels);
    config.supportedVideoFormats = (int)s->configuration.video_formats; config.clientRefreshRateX100 = s->configuration.display_refresh_rate_x100;
    // Vibepollo selects BT.2020 PQ when its display is actually HDR. Its SDR
    // fallback follows encoderCscMode, so request Rec.709 for PyroWave's SDR case.
    config.colorSpace = s->configuration.hdr && !(s->configuration.video_formats & VIDEO_FORMAT_MASK_PYROWAVE) ? COLORSPACE_REC_2020 : COLORSPACE_REC_709;
    config.colorRange = COLOR_RANGE_LIMITED; config.encryptionFlags = ENCFLG_ALL;
    memcpy(config.remoteInputAesKey, s->configuration.input_key, 16);
    uint32_t key_id = htonl(s->configuration.input_key_id); memcpy(config.remoteInputAesIv, &key_id, sizeof(key_id));
    DECODER_RENDERER_CALLBACKS video; LiInitializeVideoCallbacks(&video);
    video.setup = video_setup; video.start = video_start; video.stop = video_stop; video.cleanup = video_cleanup;
    video.capabilities = CAPABILITY_PULL_RENDERER; // Never DIRECT_SUBMIT: VT calls can block.
    AUDIO_RENDERER_CALLBACKS audio; LiInitializeAudioCallbacks(&audio);
    audio.init = audio_init; audio.start = audio_start; audio.stop = audio_stop;
    audio.cleanup = audio_cleanup; audio.decodeAndPlaySample = audio_decode;
    audio.capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;
    CONNECTION_LISTENER_CALLBACKS events; LiInitializeConnectionCallbacks(&events);
    events.stageStarting = stage_start; events.stageFailed = stage_fail; events.connectionStarted = started;
    events.connectionTerminated = terminated; events.connectionStatusUpdate = quality; events.setHdrMode = hdr;
    events.rumble = rumble; events.logMessage = log_message; events.setMotionEventState = motion_state;
    // Sunshine-protocol trigger rumble (0x5500), sent only to controllers whose arrival advertised it.
    events.rumbleTriggers = rumble_triggers;
    // Host light color and DualSense adaptive trigger effects (Sunshine 0x5502/0x5503).
    events.setControllerLED = controller_led; events.setAdaptiveTriggers = adaptive_triggers;
    // Vibepollo sends 0x5504/0x5505 only to controllers whose arrival advertised them.
    LiSetRouteDiagnosticsEnabled(s->configuration.route_diagnostics);
    // Experimental route policy for this start's resolution only; common-c calls the
    // classifier synchronously on this thread and forgets it when resolution ends.
    bool wired_first = s->configuration.route_policy == SF_ROUTE_POLICY_WIRED_FIRST;
    LiSetRoutePolicy(wired_first ? LI_ROUTE_POLICY_WIRED_FIRST
        : s->configuration.route_policy == SF_ROUTE_POLICY_IPV4_FIRST ? LI_ROUTE_POLICY_IPV4_FIRST : LI_ROUTE_POLICY_SYSTEM_ORDER,
        wired_first ? route_egress_class : NULL, NULL);
    s->route_wired = s->configuration.route_diagnostics ? route_wired_interface() : SF_ROUTE_WIRED_NOT_EVALUATED;
    // Readers during the start see IN_PROGRESS, not "no start", until a capture point.
    if (s->configuration.route_diagnostics) route_set_state(s, SF_ROUTE_STATE_NONE, SF_ROUTE_STATE_IN_PROGRESS);
    route_starting_stream = s;
    int result = LiStartConnectionWithSteamController(&server, &config, &events, &video, &audio, s, 0, s, 0,
        steam_haptic, steam_settings);
    route_capture(s);
    // common-c returned without any record: it never collected for this start.
    route_set_state(s, SF_ROUTE_STATE_IN_PROGRESS, SF_ROUTE_STATE_NONE);
    route_starting_stream = NULL;
    LiSetRouteDiagnosticsEnabled(false);
    LiSetRoutePolicy(LI_ROUTE_POLICY_SYSTEM_ORDER, NULL, NULL);
    if (bound) {
        bound_capture(s, SF_BOUND_ACTIVE);
        // A failed start already stopped its connection inside common-c.
        if (result) LiClearBoundInterface();
    }
    pthread_mutex_lock(&s->api_mutex);
    atomic_store_explicit(&s->state, result == 0 ? STREAMING : STOPPED, memory_order_release);
    pthread_mutex_unlock(&s->api_mutex);
    if (result) {
        pthread_mutex_lock(&active_mutex); active_stream = NULL; pthread_mutex_unlock(&active_mutex);
    } else if (atomic_load(&s->cancelled)) {
        sf_stream_stop(s); result = -20002;
    }
    return result;
}
void sf_stream_cancel_start(SFStream *s) {
    atomic_store_explicit(&s->cancelled, true, memory_order_release);
    pthread_mutex_lock(&active_mutex);
    if (active_stream == s && atomic_load_explicit(&s->state, memory_order_acquire) == STARTING) LiInterruptConnection();
    pthread_mutex_unlock(&active_mutex);
}
// Releases held input. Controllers stay attached with neutral state, so an input pause such as
// focus loss keeps each one's host slot and the bridge's touch/motion admission for it;
// `detach` (stream termination only) forgets them.
static void release_inputs_locked(SFStream *s, bool detach) {
    bool touches_active = false;
    for (unsigned i = 0; i < MAX_TOUCH_CONTACTS; ++i) touches_active |= s->touch_contacts[i].active;
    if (touches_active) {
        // Accepted contacts owe cleanup even if permissions/capabilities later
        // change. Send before STOPPING retires common-c's input queue, then
        // retire local ownership even if that queue rejects the cancellation.
        s->send_touch(s, LI_TOUCH_EVENT_CANCEL_ALL, 0, 0, 0, 0, 0, 0, LI_ROT_UNKNOWN);
        memset(s->touch_contacts, 0, sizeof(s->touch_contacts));
    }
    for (unsigned i = 0; i < 256; ++i) if (s->held_keys[i]) {
        s->send_key(s, s->held_keys[i], KEY_ACTION_UP, 0, 0); s->held_keys[i] = 0;
    }
    for (int i = 1; i < 6; ++i) if (s->held_mouse[i]) {
        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, i); s->held_mouse[i] = false;
    }
    // A host integrating gyro must not keep the last angular rate after input is released.
    // gyro_mask only holds indices that had a nonzero rate accepted. A zero the input queue
    // rejects keeps its bit, so the next release retries it; terminal stop retires it.
    uint16_t owed = 0;
    for (int i = 0; i < 16; ++i) if (s->gyro_mask & (1u << i))
        if (s->send_motion(s, (uint8_t)i, LI_MOTION_TYPE_GYRO, 0, 0, 0) != 0) owed |= (uint16_t)(1u << i);
    s->gyro_mask = owed;
    // Neutral state for every attached controller, keeping it attached at the host.
    for (int i = 0; i < 16; ++i) if (s->controller_mask & (1u << i))
        LiSendMultiControllerEvent((short)i, (short)s->controller_mask, 0, 0, 0, 0, 0, 0, 0);
    if (detach) s->controller_mask = 0;
}
uint16_t sf_stream_release_inputs(SFStream *s) {
    pthread_mutex_lock(&s->api_mutex);
    if (atomic_load_explicit(&s->state, memory_order_acquire) == STREAMING) release_inputs_locked(s, false);
    uint16_t owed = s->gyro_mask;
    pthread_mutex_unlock(&s->api_mutex);
    return owed;
}
void sf_stream_stop(SFStream *s) {
    pthread_mutex_lock(&s->api_mutex);
    if (atomic_load_explicit(&s->state, memory_order_acquire) != STREAMING) { pthread_mutex_unlock(&s->api_mutex); return; }
    release_inputs_locked(s, true); atomic_store_explicit(&s->state, STOPPING, memory_order_release);
    pthread_mutex_unlock(&s->api_mutex);
    LiStopConnection(); // Serialized after start, never concurrently, joins pull worker before destroying queues.
    if (s->configuration.bound_interface_index) {
        // Every worker that could create or use a bound socket has been joined.
        bound_capture(s, SF_BOUND_ACTIVE);
        LiClearBoundInterface();
    }
    pthread_mutex_lock(&active_mutex); if (active_stream == s) active_stream = NULL; pthread_mutex_unlock(&active_mutex);
    // The connection is gone: an owed gyro zero has no host left to reach.
    pthread_mutex_lock(&s->api_mutex); s->gyro_mask = 0; atomic_store_explicit(&s->state, STOPPED, memory_order_release); pthread_mutex_unlock(&s->api_mutex);
}
void sf_stream_destroy(SFStream *s) {
    if (!s) return;
    sf_stream_stop(s);
    free((void *)s->configuration.address); free((void *)s->configuration.app_version);
    free((void *)s->configuration.gfe_version); free((void *)s->configuration.rtsp_url);
    free(s->frame_buffer); free(s->frame_fragments); pthread_mutex_destroy(&s->api_mutex); pthread_mutex_destroy(&s->telemetry_mutex); pthread_mutex_destroy(&s->route_mutex); free(s);
}
void sf_stream_request_idr(SFStream *s) {
    pthread_mutex_lock(&s->api_mutex);
    if (atomic_load_explicit(&s->state, memory_order_acquire) == STREAMING && !uses_pyrowave(s)) LiRequestIdrFrame();
    pthread_mutex_unlock(&s->api_mutex);
}
#define PERMISSION(bit) (!s->configuration.has_permissions || (s->configuration.permissions & (bit)) != 0)
#define INPUT_BEGIN pthread_mutex_lock(&s->api_mutex); int r = -1; if (atomic_load_explicit(&s->state, memory_order_acquire) == STREAMING) {
#define INPUT_END } pthread_mutex_unlock(&s->api_mutex); return r
static SFNativeTouchAvailability native_touch_availability_locked(SFStream *s) {
    if (atomic_load_explicit(&s->state, memory_order_acquire) != STREAMING) return SF_NATIVE_TOUCH_NOT_STREAMING;
    if (!PERMISSION(TOUCH_PERMISSION)) return SF_NATIVE_TOUCH_DENIED;
    return s->host_features(s) & LI_FF_PEN_TOUCH_EVENTS ? SF_NATIVE_TOUCH_SUPPORTED : SF_NATIVE_TOUCH_UNSUPPORTED;
}
SFNativeTouchAvailability sf_stream_native_touch_availability(SFStream *s) {
    pthread_mutex_lock(&s->api_mutex);
    SFNativeTouchAvailability availability = native_touch_availability_locked(s);
    pthread_mutex_unlock(&s->api_mutex);
    return availability;
}
int sf_stream_touch(SFStream *s, SFTouchEventPhase phase, uint32_t id, float x, float y, float pressure) {
    pthread_mutex_lock(&s->api_mutex);
    int result = -1;
    if (atomic_load_explicit(&s->state, memory_order_acquire) != STREAMING) goto done;
    if (!isfinite(x) || !isfinite(y) || !isfinite(pressure) || x < 0 || x > 1 || y < 0 || y > 1 || pressure < 0 || pressure > 1) {
        result = -4; goto done;
    }
    uint8_t event;
    switch (phase) {
        case SF_TOUCH_DOWN: event = LI_TOUCH_EVENT_DOWN; break;
        case SF_TOUCH_MOVE: event = LI_TOUCH_EVENT_MOVE; break;
        case SF_TOUCH_UP: event = LI_TOUCH_EVENT_UP; break;
        case SF_TOUCH_CANCEL: event = LI_TOUCH_EVENT_CANCEL; break;
        default: result = -4; goto done;
    }
    unsigned slot = MAX_TOUCH_CONTACTS, free_slot = MAX_TOUCH_CONTACTS;
    for (unsigned i = 0; i < MAX_TOUCH_CONTACTS; ++i) {
        if (s->touch_contacts[i].active && s->touch_contacts[i].id == id) slot = i;
        if (!s->touch_contacts[i].active && free_slot == MAX_TOUCH_CONTACTS) free_slot = i;
    }
    bool terminal = phase == SF_TOUCH_UP || phase == SF_TOUCH_CANCEL;
    if ((phase == SF_TOUCH_DOWN && slot != MAX_TOUCH_CONTACTS) || (phase != SF_TOUCH_DOWN && slot == MAX_TOUCH_CONTACTS)) {
        result = -4; goto done;
    }
    SFNativeTouchAvailability availability = native_touch_availability_locked(s);
    if (availability != SF_NATIVE_TOUCH_SUPPORTED) {
        if (!terminal) { result = availability == SF_NATIVE_TOUCH_DENIED ? -2 : -3; goto done; }
        // A previously accepted contact still owes a terminal event. Cancel
        // rather than submit new position/pressure data after admission closes.
        event = LI_TOUCH_EVENT_CANCEL; x = y = pressure = 0;
    }
    if (phase == SF_TOUCH_DOWN) {
        if (free_slot == MAX_TOUCH_CONTACTS) { result = -5; goto done; }
        slot = free_slot;
    }
    if (event == LI_TOUCH_EVENT_CANCEL) x = y = pressure = 0;
    result = s->send_touch(s, event, id, x, y, pressure, 0, 0, LI_ROT_UNKNOWN);
    if (result == 0) {
        if (terminal) s->touch_contacts[slot].active = false;
        else if (phase == SF_TOUCH_DOWN) { s->touch_contacts[slot].id = id; s->touch_contacts[slot].active = true; }
    }
    // Failed terminal sends retain their slot so release_inputs can cancel all.
done:
    pthread_mutex_unlock(&s->api_mutex);
    return result;
}
int sf_stream_mouse_move(SFStream *s, int16_t x, int16_t y) { if (!PERMISSION(0x800)) return -2; INPUT_BEGIN r = LiSendMouseMoveEvent(x, y); INPUT_END; }
int sf_stream_mouse_position(SFStream *s, int16_t x, int16_t y, int16_t w, int16_t h) {
    if (!PERMISSION(0x800)) return -2;
    if (w <= 0 || h <= 0 || x < 0 || y < 0 || x >= w || y >= h) return -1;
    INPUT_BEGIN r = LiSendMousePositionEvent(x, y, w, h); INPUT_END;
}
int sf_stream_mouse_button(SFStream *s, int button, bool pressed) {
    if (!PERMISSION(0x800)) return -2;
    if (button < 1 || button > 5) return -1;
    INPUT_BEGIN r = LiSendMouseButtonEvent(pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, button);
    if (!r) s->held_mouse[button] = pressed; INPUT_END;
}
int sf_stream_key(SFStream *s, uint16_t key, bool pressed, uint8_t modifiers) {
    if (!PERMISSION(0x1000)) return -2;
    // GameStream keyboard events carry 0x8000 | Win32 VK (Qt/iOS reference).
    // Idempotent normalization also accepts callers that already set the marker.
    key |= 0x8000u;
    INPUT_BEGIN r = s->send_key(s, key, pressed ? KEY_ACTION_DOWN : KEY_ACTION_UP, (char)modifiers, 0);
    if (!r) s->held_keys[key & 255] = pressed ? key : 0; INPUT_END;
}
static bool valid_utf8_text(const char *text, size_t length) {
    if (length > SF_MAX_UTF8_TEXT_BYTES || (length && !text)) return false;
    const unsigned char *bytes = (const unsigned char *)text;
    for (size_t i = 0; i < length;) {
        unsigned char first = bytes[i++];
        if (!first) return false;
        if (first < 0x80) continue;
        unsigned following; uint32_t scalar, minimum;
        if (first >= 0xC2 && first <= 0xDF) { following = 1; scalar = first & 0x1F; minimum = 0x80; }
        else if (first >= 0xE0 && first <= 0xEF) { following = 2; scalar = first & 0x0F; minimum = 0x800; }
        else if (first >= 0xF0 && first <= 0xF4) { following = 3; scalar = first & 0x07; minimum = 0x10000; }
        else return false;
        if (following > length - i) return false;
        while (following--) {
            unsigned char next = bytes[i++];
            if ((next & 0xC0) != 0x80) return false;
            scalar = (scalar << 6) | (next & 0x3F);
        }
        if (scalar < minimum || scalar > 0x10FFFF || (scalar >= 0xD800 && scalar <= 0xDFFF)) return false;
    }
    return true;
}
int sf_stream_text(SFStream *s, const char *text, size_t length) {
    pthread_mutex_lock(&s->api_mutex);
    int result = -1;
    if (atomic_load_explicit(&s->state, memory_order_acquire) != STREAMING) goto done;
    if (!PERMISSION(0x1000)) { result = -2; goto done; }
    if (!valid_utf8_text(text, length)) { result = -4; goto done; }
    result = length ? s->send_text(s, text, (unsigned int)length) : 0;
done:
    pthread_mutex_unlock(&s->api_mutex);
    return result;
}
static uint8_t key_modifier(uint8_t key) {
    switch (key) {
        case 0x10: case 0xA0: case 0xA1: return MODIFIER_SHIFT;
        case 0x11: case 0xA2: case 0xA3: return MODIFIER_CTRL;
        case 0x12: case 0xA4: case 0xA5: return MODIFIER_ALT;
        case 0x5B: case 0x5C: return MODIFIER_META;
        default: return 0;
    }
}
static uint8_t held_key_modifiers(const SFStream *s, int excluding) {
    uint8_t modifiers = 0;
    for (unsigned i = 0; i < 256; ++i) if ((int)i != excluding && s->held_keys[i]) modifiers |= key_modifier((uint8_t)i);
    return modifiers;
}
static int key_stroke_locked(SFStream *s, uint16_t key, uint8_t modifiers) {
    if (atomic_load_explicit(&s->state, memory_order_acquire) != STREAMING) return -1;
    if (!PERMISSION(0x1000)) return -2;
    if (!key || (key > 255 && (key & 0xFF00) != 0x8000) || (modifiers & ~0x0F)) return -4;
    uint8_t primary = (uint8_t)key;
    if (!primary || s->held_keys[primary] || (key_modifier(primary) & held_key_modifiers(s, -1))) return -4;
    uint16_t keys[5]; unsigned count = 0, admitted = 0;
    const uint8_t modifier_keys[] = { 0x10, 0x11, 0x12, 0x5B };
    uint8_t existing = held_key_modifiers(s, -1);
    for (unsigned i = 0; i < sizeof(modifier_keys); ++i) {
        uint8_t flag = key_modifier(modifier_keys[i]);
        if ((modifiers & flag) && !(existing & flag) && !(key_modifier(primary) & flag))
            keys[count++] = 0x8000u | modifier_keys[i];
    }
    keys[count++] = 0x8000u | primary;
    int result = 0;
    for (unsigned i = 0; i < count; ++i) {
        uint8_t down_modifiers = held_key_modifiers(s, -1) | key_modifier((uint8_t)keys[i]);
        int sent = s->send_key(s, keys[i], KEY_ACTION_DOWN, (char)down_modifiers, 0);
        if (sent) { result = sent; break; }
        s->held_keys[keys[i] & 255] = keys[i]; ++admitted;
    }
    // Reverse release covers normal completion and failed partial admission.
    // Only newly acquired keys are released; physical modifiers are preserved.
    while (admitted) {
        uint16_t released = keys[--admitted];
        uint8_t up_modifiers = held_key_modifiers(s, released & 255);
        int sent = s->send_key(s, released, KEY_ACTION_UP, (char)up_modifiers, 0);
        if (!sent) s->held_keys[released & 255] = 0;
        else if (!result) result = sent;
    }
    return result;
}
int sf_stream_key_stroke(SFStream *s, uint16_t key, uint8_t modifiers) {
    pthread_mutex_lock(&s->api_mutex);
    int result = key_stroke_locked(s, key, modifiers);
    pthread_mutex_unlock(&s->api_mutex);
    return result;
}
int sf_stream_key_chord(SFStream *s, SFHostKeyboardShortcut shortcut) {
    pthread_mutex_lock(&s->api_mutex);
    int result;
    switch (shortcut) {
        case SF_KEY_CHORD_WINDOWS: result = key_stroke_locked(s, 0x5B, 0); break;
        case SF_KEY_CHORD_ALT_TAB: result = key_stroke_locked(s, 0x09, MODIFIER_ALT); break;
        case SF_KEY_CHORD_ALT_F4: result = key_stroke_locked(s, 0x73, MODIFIER_ALT); break;
        case SF_KEY_CHORD_BACKSPACE: result = key_stroke_locked(s, 0x08, 0); break;
        case SF_KEY_CHORD_ENTER: result = key_stroke_locked(s, 0x0D, 0); break;
        default: result = -4; break;
    }
    pthread_mutex_unlock(&s->api_mutex);
    return result;
}
int sf_stream_scroll(SFStream *s, int16_t vertical, int16_t horizontal) {
    if (!PERMISSION(0x800)) return -2;
    INPUT_BEGIN r = vertical ? LiSendHighResScrollEvent(vertical) : 0;
    if (horizontal) { int h = LiSendHighResHScrollEvent(horizontal); if (!r) r = h; } INPUT_END;
}
bool sf_stream_controller_available(SFStream *s) {
    return PERMISSION(0x100) && atomic_load_explicit(&s->state, memory_order_acquire) == STREAMING;
}
int sf_stream_controller_arrival(SFStream *s, uint8_t index, uint16_t mask, uint8_t type,
                                 uint32_t supported_buttons, uint16_t capabilities) {
    if (!PERMISSION(0x100)) return -2;
    if (index >= 16 || !(mask & (1u << index)) || type > LI_CTYPE_STEAM) return -1;
    INPUT_BEGIN
        r = LiSendControllerArrivalEvent(index, mask, type, supported_buttons, capabilities);
        if (!r) s->controller_mask = mask;
    INPUT_END;
}
int sf_stream_controller_touch(SFStream *s, uint8_t index, uint8_t phase, uint8_t pad, uint32_t finger,
                               float x, float y, float pressure) {
    if (!PERMISSION(0x100)) return -2;
    if (index >= 16 || pad > 1) return -1;
    INPUT_BEGIN
        if (s->controller_mask & (1u << index))
            r = LiSendControllerTouchEvent2(index, phase, pad, finger, x, y, pressure);
    INPUT_END;
}
int sf_stream_controller(SFStream *s, uint8_t index, uint16_t mask, uint32_t buttons,
    uint8_t lt, uint8_t rt, int16_t lx, int16_t ly, int16_t rx, int16_t ry) {
    if (!PERMISSION(0x100)) return -2;
    if (index > 15) return -1;
    INPUT_BEGIN r = LiSendMultiControllerEvent(index, (short)mask, (int)buttons, lt, rt, lx, ly, rx, ry);
    // A controller the host removed owes no gyro zero.
    if (!r) { s->controller_mask = mask; s->gyro_mask &= mask; } INPUT_END;
}
int sf_stream_controller_motion(SFStream *s, uint8_t index, uint8_t type, float x, float y, float z) {
    if (!PERMISSION(0x100)) return -2;
    if (index >= 16 || (type != LI_MOTION_TYPE_ACCEL && type != LI_MOTION_TYPE_GYRO) ||
        !isfinite(x) || !isfinite(y) || !isfinite(z)) return -1;
    INPUT_BEGIN
        if (s->controller_mask & (1u << index)) {
            r = s->send_motion(s, index, type, x, y, z);
            if (!r && type == LI_MOTION_TYPE_GYRO) {
                if (x != 0 || y != 0 || z != 0) s->gyro_mask |= (uint16_t)(1u << index);
                else s->gyro_mask &= (uint16_t)~(1u << index);
            }
        }
    INPUT_END;
}
int sf_stream_controller_battery(SFStream *s, uint8_t index, uint8_t state, uint8_t percent) {
    if (!PERMISSION(0x100)) return -2;
    if (index >= 16 || state > LI_BATTERY_STATE_FULL || (percent > 100 && percent != LI_BATTERY_PERCENTAGE_UNKNOWN)) return -1;
    INPUT_BEGIN
        if (s->controller_mask & (1u << index)) r = s->send_battery(s, index, state, percent);
    INPUT_END;
}
int sf_stream_controller_steam_attributes(SFStream *s, uint8_t index, const SFSteamControllerAttributes *a) {
    if (!PERMISSION(0x100)) return -2;
    if (index >= 16 || !a || a->transport > LI_SCATTR_TRANSPORT_PUCK) return -1;
    LI_STEAM_CONTROLLER_ATTRIBUTES v = {
        .transport = a->transport, .validMask = a->valid_mask,
        .firmwareBuildTime = a->firmware_build_time, .bootloaderBuildTime = a->bootloader_build_time,
        .boardRevision = a->board_revision, .capabilities = a->capabilities,
        .radioFirmwareBuildTime = a->radio_firmware_build_time, .dongleFirmwareBuildTime = a->dongle_firmware_build_time };
    memcpy(v.buildId, a->build_id, sizeof(v.buildId)); memcpy(v.unitSerial, a->unit_serial, sizeof(v.unitSerial));
    memcpy(v.boardSerial, a->board_serial, sizeof(v.boardSerial));
    INPUT_BEGIN
        if (s->controller_mask & (1u << index)) r = s->send_steam_attributes(s, index, &v);
    INPUT_END;
}
bool sf_stream_diagnostics(SFStream *s, SFTransportDiagnostics *d) {
    memset(d, 0, sizeof(*d));
    pthread_mutex_lock(&s->api_mutex);
    if (atomic_load_explicit(&s->state, memory_order_acquire) != STREAMING) { pthread_mutex_unlock(&s->api_mutex); return false; }
    d->rtt_available = LiGetEstimatedRttInfo(&d->rtt_ms, &d->rtt_variance_ms);
    d->pending_video_frames = LiGetPendingVideoFrames();
    d->pending_audio_ms = LiGetPendingAudioDuration();
    sf_audio_stats(s->audio, &d->audio_queued_frames, &d->audio_underrun_frames, &d->audio_overrun_frames);
    d->video = video_telemetry_snapshot(s);
    sf_common_video_frame_counts(&d->video.received_frames, &d->video.network_lost_frames);
    struct sockaddr_storage address; socklen_t length = sizeof(address);
    if (sf_common_video_local_address(&address, &length)) {
        getnameinfo((struct sockaddr *)&address, length, d->local_address, sizeof(d->local_address), NULL, 0, NI_NUMERICHOST);
        struct ifaddrs *interfaces;
        if (getifaddrs(&interfaces) == 0) {
            for (struct ifaddrs *i = interfaces; i; i = i->ifa_next) {
                if (!i->ifa_addr || i->ifa_addr->sa_family != address.ss_family) continue;
                bool match = false;
                if (address.ss_family == AF_INET)
                    match = ((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr == ((struct sockaddr_in *)&address)->sin_addr.s_addr;
                else if (address.ss_family == AF_INET6)
                    match = memcmp(&((struct sockaddr_in6 *)i->ifa_addr)->sin6_addr, &((struct sockaddr_in6 *)&address)->sin6_addr, sizeof(struct in6_addr)) == 0;
                if (match) { strlcpy(d->interface_name, i->ifa_name, sizeof(d->interface_name)); break; }
            }
            freeifaddrs(interfaces);
        }
    }
    pthread_mutex_unlock(&s->api_mutex); return true;
}
const char *sf_stream_launch_query(void) { return LiGetLaunchUrlQueryParameters(); }

typedef struct { unsigned completions, submissions; int result; } TestFrameContext;
static void test_complete(void *context, int result) { TestFrameContext *c = context; ++c->completions; c->result = result; }
static int test_submit(void *context, const SFVideoFrame *frame) {
    TestFrameContext *c = context; ++c->submissions;
    if (frame->length != 6 || memcmp(frame->bytes, "abcdef", 6)) return DR_NEED_IDR;
    return c->result;
}
int sf_stream_validate_frame_ownership(unsigned scenario, unsigned *completions, unsigned *submissions) {
    TestFrameContext c = { .result = scenario == 1 ? DR_NEED_IDR : DR_OK };
    SFStream s = { .context = &c, .callbacks.video = test_submit };
    pthread_mutex_init(&s.telemetry_mutex, NULL);
    uint8_t buffer[8]; s.frame_buffer = buffer;
    LENTRY second = { .data = "def", .length = 3 };
    LENTRY first = { .data = "abc", .length = 3, .next = &second };
    DECODE_UNIT du = { .fullLength = 6, .bufferList = &first };
    if (scenario == 2) du.fullLength = 5;
    if (scenario == 3) atomic_store(&s.video_stopping, true);
    if (scenario == 4) du.fullLength = MAX_COMPRESSED_FRAME + 1;
    if (scenario == 5) second.next = &first;
    int result = consume_frame(&s, &c, &du, test_complete);
    *completions = c.completions; *submissions = c.submissions;
    pthread_mutex_destroy(&s.telemetry_mutex);
    return result;
}

static int test_pyrowave_submit(void *context, const SFVideoFrame *frame) {
    TestFrameContext *c = context; ++c->submissions;
    const uint8_t expected[] = {'a', 'b', 0, 0, 'e', 'f'};
    if (frame->length != sizeof(expected) || memcmp(frame->bytes, expected, sizeof(expected)) ||
        frame->pyrowave_fragment_count != 3 || frame->pyrowave_critical_packets != 1 || !frame->is_idr ||
        !frame->hdr_active || !frame->hdr_metadata_valid || frame->hdr_metadata.red_x != 32000 ||
        frame->hdr_metadata.white_y != 16450 || frame->hdr_metadata.max_display_luminance != 1000 ||
        frame->hdr_metadata.min_display_luminance != 1 || frame->hdr_metadata.max_content_light_level != 1200 ||
        frame->hdr_metadata.max_frame_average_light_level != 400 || frame->hdr_metadata.max_full_frame_luminance != 500) return DR_NEED_IDR;
    const uint32_t kinds[] = { SF_VIDEO_FRAGMENT_RECORD_START, SF_VIDEO_FRAGMENT_LOST, SF_VIDEO_FRAGMENT_DATA };
    for (unsigned i = 0; i < 3; ++i) {
        const SFVideoFragment *fragment = &frame->pyrowave_fragments[i];
        if (fragment->offset != i * 2 || fragment->length != 2 || fragment->kind != kinds[i]) return DR_NEED_IDR;
    }
    return DR_OK;
}
bool sf_stream_validate_pyrowave_sideband(void) {
    TestFrameContext c = {0};
    SFStream s = { .configuration.video_formats = VIDEO_FORMAT_PYROWAVE, .negotiated_video_format = VIDEO_FORMAT_PYROWAVE,
        .context = &c, .callbacks.video = test_pyrowave_submit };
    pthread_mutex_init(&s.telemetry_mutex, NULL);
    uint8_t bytes[6]; SFVideoFragment fragments[3]; s.frame_buffer = bytes; s.frame_fragments = fragments;
    LENTRY third = { .data = "ef", .length = 2, .bufferType = BUFFER_TYPE_PICDATA };
    LENTRY second = { .data = "xx", .length = 2, .bufferType = BUFFER_TYPE_LOST, .next = &third };
    LENTRY first = { .data = "ab", .length = 2, .bufferType = BUFFER_TYPE_RECORD_START, .next = &second };
    DECODE_UNIT du = { .fullLength = 6, .bufferList = &first, .frameType = FRAME_TYPE_IDR, .pyrowaveCriticalPackets = 1,
        .hdrActive = true, .hdrMetadataValid = true, .hdrMetadata = { .displayPrimaries = {{32000, 16500}, {15000, 30000}, {7500, 3000}},
            .whitePoint = {15635, 16450}, .maxDisplayLuminance = 1000, .minDisplayLuminance = 1,
            .maxContentLightLevel = 1200, .maxFrameAverageLightLevel = 400, .maxFullFrameLuminance = 500 } };
    int result = consume_frame(&s, &c, &du, test_complete);
    bool valid = result == DR_OK && c.completions == 1 && c.submissions == 1;
    // A non-PyroWave buffer type must not become record metadata or escape validation.
    first.bufferType = BUFFER_TYPE_SPS;
    result = consume_frame(&s, &c, &du, test_complete);
    valid &= result == DR_NEED_IDR && c.completions == 2 && c.submissions == 1;
    pthread_mutex_destroy(&s.telemetry_mutex);
    return valid;
}

typedef struct {
    DECODE_UNIT units[32];
    LENTRY entries[32];
    uint8_t payloads[32][8];
    unsigned completed[32], submitted[32], next, count, polls;
    int statuses[32];
    SFStream *stream;
    bool cancel_on_poll, reject, expect_pyrowave;
    uint32_t setup_format;
} TestFrameQueue;
typedef struct { TestFrameQueue *queue; unsigned index; } TestQueuedFrame;
static bool test_poll_queued_frame(void *context, VIDEO_FRAME_HANDLE *handle, PDECODE_UNIT *unit) {
    TestQueuedFrame *handles = context;
    TestFrameQueue *queue = handles[0].queue;
    ++queue->polls;
    if (queue->next >= queue->count) return false;
    unsigned index = queue->next++;
    *handle = &handles[index]; *unit = &queue->units[index];
    if (queue->cancel_on_poll) atomic_store_explicit(&queue->stream->video_stopping, true, memory_order_release);
    return true;
}
static void test_complete_queued_frame(void *context, int status) {
    TestQueuedFrame *handle = context;
    ++handle->queue->completed[handle->index];
    handle->queue->statuses[handle->index] = status;
}
static int test_setup_queued_frame(void *context, const SFVideoDescription *description) {
    TestFrameQueue *queue = context;
    queue->setup_format = description->format;
    return 0;
}
static int test_submit_queued_frame(void *context, const SFVideoFrame *frame) {
    TestFrameQueue *queue = context;
    if (!frame->frame_id || frame->frame_id > queue->count) return DR_NEED_IDR;
    unsigned index = (unsigned)frame->frame_id - 1;
    ++queue->submitted[index];
    // The selected first submission retains its own sequence header and trace,
    // so skipping older AUs never removes the decoder's only configuration.
    if (frame->length != sizeof(queue->payloads[index]) ||
        memcmp(frame->bytes, queue->payloads[index], frame->length) ||
        frame->receive_time_us != queue->units[index].receiveTimeUs ||
        frame->enqueue_time_us != queue->units[index].enqueueTimeUs ||
        frame->last_required_packet_uptime_ns != (queue->units[index].lastRequiredPacketReceiveTimeUs ?
            sf_common_clock_epoch_ns() + queue->units[index].lastRequiredPacketReceiveTimeUs * 1000 : 0) ||
        frame->fec_ready_uptime_ns != (queue->units[index].fecReadyTimeUs ?
            sf_common_clock_epoch_ns() + queue->units[index].fecReadyTimeUs * 1000 : 0) ||
        frame->queue_offer_uptime_ns != (queue->units[index].queueOfferTimeUs ?
            sf_common_clock_epoch_ns() + queue->units[index].queueOfferTimeUs * 1000 : 0) ||
        frame->transport_handoff_uptime_ns < sf_common_clock_epoch_ns() ||
        frame->payload_bytes != frame->length || frame->transport_partial != queue->units[index].transportPartial ||
        frame->rtp_timestamp != queue->units[index].rtpTimestamp ||
        frame->pyrowave_fragment_count != (queue->expect_pyrowave ? 1u : 0u) ||
        (frame->pyrowave_fragments != NULL) != queue->expect_pyrowave) return DR_NEED_IDR;
    return queue->reject ? DR_NEED_IDR : DR_OK;
}
bool sf_stream_validate_pyrowave_queue_ownership(void) {
    bool valid = true;
    // Single AU, burst, continuous refill bound, HEVC/AV1 FIFO, cancellation
    // before/during acquisition, decoder rejection after local replacement,
    // and mixed offers that negotiate HEVC/AV1 and retain reference AUs.
    for (unsigned scenario = 0; scenario < 10; ++scenario) {
        TestFrameQueue queue = {.next = 1, .count = scenario == 0 ? 1 : scenario == 2 ? 32 : 15};
        TestQueuedFrame handles[32];
        uint32_t selected_format = scenario == 3 || scenario == 8 ? VIDEO_FORMAT_H265 :
            scenario == 4 || scenario == 9 ? VIDEO_FORMAT_AV1_MAIN8 : VIDEO_FORMAT_PYROWAVE;
        SFStream s = {.configuration.video_formats = scenario >= 8 ?
            VIDEO_FORMAT_PYROWAVE | VIDEO_FORMAT_H265 | VIDEO_FORMAT_AV1_MAIN8 : selected_format,
            .context = &queue, .callbacks.video = test_submit_queued_frame, .callbacks.setup = test_setup_queued_frame};
        queue.stream = &s; queue.cancel_on_poll = scenario == 6; queue.reject = scenario == 7;
        queue.expect_pyrowave = scenario != 3 && scenario != 4 && scenario < 8;
        valid &= video_setup((int)selected_format, 64, 64, 165, &s, 0) == 0 &&
            queue.setup_format == selected_format && atomic_load(&s.negotiated_video_format) == selected_format;
        pthread_mutex_init(&s.telemetry_mutex, NULL);
        uint8_t bytes[8]; SFVideoFragment fragments[1]; s.frame_buffer = bytes; s.frame_fragments = fragments;
        for (unsigned i = 0; i < queue.count; ++i) {
            // Extended sequence header, code 0, each AU with an independent sequence.
            uint32_t header = 0x80000000u | ((i & 7u) << 28) | 63u | (63u << 14);
            for (unsigned j = 0; j < 4; ++j) queue.payloads[i][j] = (uint8_t)(header >> (8 * j));
            queue.entries[i] = (LENTRY){.data = (char *)queue.payloads[i], .length = 8,
                .bufferType = queue.expect_pyrowave ? BUFFER_TYPE_PICDATA : BUFFER_TYPE_SPS};
            queue.units[i] = (DECODE_UNIT){.bufferList = &queue.entries[i], .fullLength = 8,
                .frameNumber = i + 1, .frameType = FRAME_TYPE_IDR, .receiveTimeUs = 1000000 + i * 6000,
                .enqueueTimeUs = 1000500 + i * 6000, .rtpTimestamp = 540 * (i + 1)};
            // Mix unavailable, complete and partial transport samples. Queue
            // replacement must keep this metadata attached to the selected AU.
            if (i % 3) {
                queue.units[i].transportPartial = i % 3 == 2;
                queue.units[i].lastRequiredPacketReceiveTimeUs = i % 3 == 1 ? 1000300 + i * 6000 : 0;
                queue.units[i].fecReadyTimeUs = 1000400 + i * 6000;
                queue.units[i].queueOfferTimeUs = 1000600 + i * 6000;
            }
            handles[i] = (TestQueuedFrame){.queue = &queue, .index = i};
        }
        if (scenario == 5) atomic_store(&s.video_stopping, true);
        VIDEO_FRAME_HANDLE handle = &handles[0]; PDECODE_UNIT unit = &queue.units[0];
        select_newest_pyrowave_frame(&s, &handle, &unit, test_poll_queued_frame, handles, test_complete_queued_frame);
        int result = consume_frame(&s, handle, unit, test_complete_queued_frame);
        unsigned selected = scenario == 2 ? MAX_PYROWAVE_QUEUE_DRAIN :
            scenario == 3 || scenario == 4 || scenario == 5 || scenario >= 8 ? 0 : scenario == 6 ? 1 : queue.count - 1;
        bool cancelled = scenario == 5 || scenario == 6;
        for (unsigned i = 0; i < queue.count; ++i) {
            valid &= queue.completed[i] == (i <= selected ? 1u : 0u);
            valid &= queue.submitted[i] == (i == selected && !cancelled ? 1u : 0u);
            if (i < selected) valid &= queue.statuses[i] == DR_OK;
        }
        valid &= result == (cancelled || queue.reject ? DR_NEED_IDR : DR_OK);
        SFVideoTransportStatistics stats = video_telemetry_snapshot(&s);
        valid &= stats.acquired_frames == selected + 1 && stats.acquired_bytes == 8 * (selected + 1) &&
            stats.compressed_stale_skips == selected && !stats.network_lost_frames &&
            stats.last_receive_uptime_ns == sf_common_clock_epoch_ns() + queue.units[selected].receiveTimeUs * 1000;
        if (scenario == 2) valid &= queue.polls == MAX_PYROWAVE_QUEUE_DRAIN && queue.next == MAX_PYROWAVE_QUEUE_DRAIN + 1;
        if (scenario == 3 || scenario == 4 || scenario == 5 || scenario >= 8) valid &= !queue.polls;
        pthread_mutex_destroy(&s.telemetry_mutex);
    }
    return valid;
}

bool sf_stream_validate_clock_mapping(void) {
    // Initialize the common-c clock before sampling the immutable epoch.
    PltGetMicroseconds();
    uint64_t before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t relative = PltGetMicroseconds();
    uint64_t after = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t mapped = sf_common_clock_epoch_ns() + relative * 1000;
    return mapped + 1000 >= before && mapped <= after;
}
typedef struct { _Atomic unsigned count; } TestEventContext;
static void test_event(void *context, int kind, int a, int b, int c, const char *message) {
    (void)kind; (void)a; (void)b; (void)c; (void)message;
    TestEventContext *events = context;
    atomic_fetch_add(&events->count, 1);
}
static void *test_event_producer(void *context) {
    (void)context;
    for (unsigned i = 0; i < 100000; ++i) emit(SF_QUALITY, 0, 0, 0, NULL);
    return NULL;
}
typedef struct {
    dispatch_semaphore_t entered, release_callback, retire_started;
    SFStream *stream;
    unsigned callbacks;
} RetirementRace;
static void blocking_test_event(void *context, int kind, int a, int b, int c, const char *message) {
    (void)kind; (void)a; (void)b; (void)c; (void)message;
    RetirementRace *race = context;
    ++race->callbacks;
    dispatch_semaphore_signal(race->entered);
    dispatch_semaphore_wait(race->release_callback, DISPATCH_TIME_FOREVER);
}
static void *one_test_event(void *context) { (void)context; emit(SF_QUALITY, 0, 0, 0, NULL); return NULL; }
static void *retire_test_event(void *context) {
    RetirementRace *race = context;
    dispatch_semaphore_signal(race->retire_started);
    pthread_mutex_lock(&active_mutex);
    active_stream = NULL; free(race->stream);
    pthread_mutex_unlock(&active_mutex);
    return NULL;
}
bool sf_stream_validate_event_retirement(void) {
    // Standalone deterministic harness only: no live session may be active.
    pthread_mutex_lock(&active_mutex);
    if (active_stream) { pthread_mutex_unlock(&active_mutex); return false; }
    pthread_mutex_unlock(&active_mutex);
    RetirementRace race = { .entered = dispatch_semaphore_create(0), .release_callback = dispatch_semaphore_create(0),
        .retire_started = dispatch_semaphore_create(0), .stream = calloc(1, sizeof(SFStream)) };
    if (!race.stream) return false;
    race.stream->context = &race; race.stream->callbacks.event = blocking_test_event;
    pthread_mutex_lock(&active_mutex); active_stream = race.stream; pthread_mutex_unlock(&active_mutex);
    pthread_t callback_thread, retirement_thread;
    if (pthread_create(&callback_thread, NULL, one_test_event, NULL)) {
        pthread_mutex_lock(&active_mutex); active_stream = NULL; free(race.stream); pthread_mutex_unlock(&active_mutex);
        dispatch_release(race.entered); dispatch_release(race.release_callback); dispatch_release(race.retire_started);
        return false;
    }
    dispatch_semaphore_wait(race.entered, DISPATCH_TIME_FOREVER);
    if (pthread_create(&retirement_thread, NULL, retire_test_event, &race)) {
        dispatch_semaphore_signal(race.release_callback); pthread_join(callback_thread, NULL);
        pthread_mutex_lock(&active_mutex); active_stream = NULL; free(race.stream); pthread_mutex_unlock(&active_mutex);
        dispatch_release(race.entered); dispatch_release(race.release_callback); dispatch_release(race.retire_started);
        return false;
    }
    dispatch_semaphore_wait(race.retire_started, DISPATCH_TIME_FOREVER);
    dispatch_semaphore_signal(race.release_callback);
    pthread_join(callback_thread, NULL); pthread_join(retirement_thread, NULL);
    dispatch_release(race.entered); dispatch_release(race.release_callback); dispatch_release(race.retire_started);
    if (race.callbacks != 1) return false;
    pthread_t producer;
    if (pthread_create(&producer, NULL, test_event_producer, NULL)) return false;
    for (unsigned i = 0; i < 1000; ++i) {
        SFStream *s = calloc(1, sizeof(*s)); TestEventContext *context = calloc(1, sizeof(*context));
        if (!s || !context) { free(s); free(context); pthread_join(producer, NULL); return false; }
        s->context = context; s->callbacks.event = test_event;
        pthread_mutex_lock(&active_mutex); active_stream = s; pthread_mutex_unlock(&active_mutex);
        // Event callbacks and context destruction synchronize on the same retirement gate.
        pthread_mutex_lock(&active_mutex); active_stream = NULL; free(context); free(s); pthread_mutex_unlock(&active_mutex);
    }
    pthread_join(producer, NULL);
    return true;
}

typedef struct { unsigned count; uint16_t keys[8]; char actions[8], modifiers[8]; } KeyWireSpy;
static int spy_key(SFStream *s, uint16_t key, char action, char modifiers, char flags) {
    (void)flags; KeyWireSpy *spy = s->context;
    if (spy->count >= 8) return -1;
    unsigned i = spy->count++; spy->keys[i] = key; spy->actions[i] = action; spy->modifiers[i] = modifiers;
    return 0;
}
bool sf_stream_validate_keyboard_wire_codes(void) {
    KeyWireSpy spy = {0}; SFStream s = { .state = STREAMING, .context = &spy, .send_key = spy_key };
    pthread_mutex_init(&s.api_mutex, NULL);
    bool ok = sf_stream_key(&s, 0x41, true, MODIFIER_SHIFT) == 0 &&
              sf_stream_key(&s, 0x8041, false, 0) == 0 &&
              sf_stream_key(&s, 0x12, true, MODIFIER_ALT) == 0;
    sf_stream_release_inputs(&s);
    ok = ok && spy.count == 4 && spy.keys[0] == 0x8041 && spy.keys[1] == 0x8041 &&
         spy.keys[2] == 0x8012 && spy.keys[3] == 0x8012 &&
         spy.actions[0] == KEY_ACTION_DOWN && spy.actions[1] == KEY_ACTION_UP &&
         spy.actions[2] == KEY_ACTION_DOWN && spy.actions[3] == KEY_ACTION_UP &&
         spy.modifiers[0] == MODIFIER_SHIFT && spy.modifiers[2] == MODIFIER_ALT && !s.held_keys[0x12];
    pthread_mutex_destroy(&s.api_mutex); return ok;
}
typedef struct {
    unsigned key_count, text_count, text_length;
    uint64_t failed_key_attempts;
    int text_result;
    uint16_t keys[256];
    char actions[256], modifiers[256], flags[256];
    char text[SF_MAX_UTF8_TEXT_BYTES];
} KeyboardTransactionSpy;
static int spy_transaction_key(SFStream *s, uint16_t key, char action, char modifiers, char flags) {
    KeyboardTransactionSpy *spy = s->context;
    if (spy->key_count >= 256) return -99;
    unsigned i = spy->key_count++;
    spy->keys[i] = key; spy->actions[i] = action; spy->modifiers[i] = modifiers; spy->flags[i] = flags;
    return i < 64 && (spy->failed_key_attempts & (UINT64_C(1) << i)) ? -31 : 0;
}
static int spy_transaction_text(SFStream *s, const char *text, unsigned int length) {
    KeyboardTransactionSpy *spy = s->context;
    if (length > sizeof(spy->text)) return -99;
    ++spy->text_count; spy->text_length = length;
    memcpy(spy->text, text, length);
    return spy->text_result;
}
static unsigned held_key_count(SFStream *s) {
    unsigned count = 0;
    for (unsigned i = 0; i < 256; ++i) count += s->held_keys[i] != 0;
    return count;
}
typedef struct { SFStream *stream; _Atomic bool valid; } KeyboardStrokeRace;
static void *keyboard_stroke_worker(void *context) {
    KeyboardStrokeRace *race = context;
    for (unsigned i = 0; i < 20; ++i)
        if (sf_stream_key_chord(race->stream, SF_KEY_CHORD_ALT_TAB)) atomic_store(&race->valid, false);
    return NULL;
}
bool sf_stream_validate_keyboard_text_and_chords(void) {
    KeyboardTransactionSpy spy = {0};
    SFStream s = { .state = CREATED, .context = &spy, .send_key = spy_transaction_key, .send_text = spy_transaction_text };
    pthread_mutex_init(&s.api_mutex, NULL);
    bool ok = sf_stream_text(&s, "", 0) == -1 && sf_stream_text(&s, "abc", 3) == -1 &&
        sf_stream_key_stroke(&s, 0x41, 0) == -1 && sf_stream_key_chord(&s, SF_KEY_CHORD_ALT_TAB) == -1 &&
        !spy.key_count && !spy.text_count;
    atomic_store_explicit(&s.state, STREAMING, memory_order_release);
    s.configuration.has_permissions = true;
    const uint32_t denied[] = { 0, 0x100, 0x200, 0x400, 0x800 };
    for (unsigned i = 0; i < sizeof(denied) / sizeof(denied[0]); ++i) {
        s.configuration.permissions = denied[i];
        ok &= sf_stream_text(&s, "", 0) == -2 && sf_stream_text(&s, "abc", 3) == -2 &&
            sf_stream_key_stroke(&s, 0x41, 0) == -2 && sf_stream_key_chord(&s, SF_KEY_CHORD_WINDOWS) == -2;
    }
    ok &= !spy.key_count && !spy.text_count;
    s.configuration.permissions = 0x1000;
    ok &= sf_stream_text(&s, NULL, 0) == 0 && !spy.text_count;
    const char text[] = "Caf\xC3\xA9 \xE7\x8C\xAB \xF0\x9F\x98\x80 e\xCC\x81";
    ok &= sf_stream_text(&s, text, sizeof(text) - 1) == 0 && spy.text_count == 1 &&
        spy.text_length == sizeof(text) - 1 && !memcmp(spy.text, text, sizeof(text) - 1);
    s.configuration.has_permissions = false;
    ok &= sf_stream_text(&s, "legacy", 6) == 0 && spy.text_count == 2;
    const unsigned char malformed[][5] = {
        {0}, {0x80}, {0xC0, 0xAF}, {0xC2}, {0xC2, 0x20}, {0xE0, 0x80, 0x80},
        {0xED, 0xA0, 0x80}, {0xF0, 0x80, 0x80, 0x80}, {0xF4, 0x90, 0x80, 0x80},
        {0xF5, 0x80, 0x80, 0x80}, {'a', 0, 'b'}, {0xF0, 0x9F, 0x98}
    };
    const size_t malformed_lengths[] = {1, 1, 2, 1, 2, 3, 3, 4, 4, 4, 3, 3};
    for (unsigned i = 0; i < sizeof(malformed_lengths) / sizeof(malformed_lengths[0]); ++i)
        ok &= sf_stream_text(&s, (const char *)malformed[i], malformed_lengths[i]) == -4;
    ok &= sf_stream_text(&s, NULL, 1) == -4 && spy.text_count == 2;
    char boundary[SF_MAX_UTF8_TEXT_BYTES + 1]; memset(boundary, 'x', sizeof(boundary));
    ok &= sf_stream_text(&s, boundary, SF_MAX_UTF8_TEXT_BYTES) == 0 && spy.text_count == 3 &&
        spy.text_length == SF_MAX_UTF8_TEXT_BYTES && !memcmp(spy.text, boundary, SF_MAX_UTF8_TEXT_BYTES);
    ok &= sf_stream_text(&s, boundary, sizeof(boundary)) == -4 && spy.text_count == 3;
    spy.text_result = LI_ERR_UNSUPPORTED;
    ok &= sf_stream_text(&s, text, sizeof(text) - 1) == LI_ERR_UNSUPPORTED && spy.text_count == 4;
    memset(&spy, 0, sizeof(spy));
    ok &= sf_stream_key_stroke(&s, 0x41, MODIFIER_SHIFT) == 0 && spy.key_count == 4 && !held_key_count(&s) &&
        spy.keys[0] == 0x8010 && spy.keys[1] == 0x8041 && spy.keys[2] == 0x8041 && spy.keys[3] == 0x8010 &&
        spy.actions[0] == KEY_ACTION_DOWN && spy.actions[1] == KEY_ACTION_DOWN &&
        spy.actions[2] == KEY_ACTION_UP && spy.actions[3] == KEY_ACTION_UP &&
        spy.modifiers[0] == MODIFIER_SHIFT && spy.modifiers[1] == MODIFIER_SHIFT &&
        spy.modifiers[2] == MODIFIER_SHIFT && spy.modifiers[3] == 0;
    ok &= sf_stream_key_stroke(&s, 0x8042, 0) == 0 && spy.keys[4] == 0x8042 && spy.keys[5] == 0x8042;
    const SFHostKeyboardShortcut shortcuts[] = { SF_KEY_CHORD_WINDOWS, SF_KEY_CHORD_ALT_TAB, SF_KEY_CHORD_ALT_F4,
        SF_KEY_CHORD_BACKSPACE, SF_KEY_CHORD_ENTER };
    const uint16_t primary_keys[] = {0x805B, 0x8009, 0x8073, 0x8008, 0x800D};
    for (unsigned i = 0; i < sizeof(shortcuts) / sizeof(shortcuts[0]); ++i) {
        memset(&spy, 0, sizeof(spy));
        bool alt = i == 1 || i == 2;
        ok &= sf_stream_key_chord(&s, shortcuts[i]) == 0 && !held_key_count(&s) && spy.key_count == (alt ? 4u : 2u);
        unsigned primary_index = alt ? 1 : 0;
        ok &= spy.keys[primary_index] == primary_keys[i] && spy.keys[primary_index + 1] == primary_keys[i] &&
            spy.actions[primary_index] == KEY_ACTION_DOWN && spy.actions[primary_index + 1] == KEY_ACTION_UP;
        if (alt) ok &= spy.keys[0] == 0x8012 && spy.keys[3] == 0x8012 &&
            spy.modifiers[1] == MODIFIER_ALT && spy.modifiers[2] == MODIFIER_ALT && spy.modifiers[3] == 0;
        for (unsigned j = 0; j < spy.key_count; ++j) ok &= spy.flags[j] == 0;
    }
    memset(&spy, 0, sizeof(spy));
    ok &= sf_stream_key_stroke(&s, 0x41, 0x0F) == 0 && spy.key_count == 10 && !held_key_count(&s) &&
        spy.modifiers[4] == 0x0F && spy.modifiers[5] == 0x0F && spy.modifiers[9] == 0;
    memset(&spy, 0, sizeof(spy));
    // Retain physical right modifiers; do not synthesize or release their left counterparts.
    ok &= sf_stream_key(&s, 0xA1, true, MODIFIER_SHIFT) == 0 && sf_stream_key(&s, 0xA3, true, MODIFIER_CTRL) == 0 &&
        sf_stream_key(&s, 0xA5, true, MODIFIER_ALT) == 0 && sf_stream_key(&s, 0x5C, true, MODIFIER_META) == 0;
    ok &= sf_stream_key_chord(&s, SF_KEY_CHORD_ALT_TAB) == 0 && spy.key_count == 6 && held_key_count(&s) == 4 &&
        spy.keys[4] == 0x8009 && spy.keys[5] == 0x8009 && spy.modifiers[4] == 0x0F && spy.modifiers[5] == 0x0F &&
        s.held_keys[0xA1] == 0x80A1 && s.held_keys[0xA3] == 0x80A3 && s.held_keys[0xA5] == 0x80A5 && s.held_keys[0x5C] == 0x805C;
    ok &= sf_stream_key_chord(&s, SF_KEY_CHORD_WINDOWS) == -4 && spy.key_count == 6;
    sf_stream_release_inputs(&s); ok &= !held_key_count(&s);
    memset(&spy, 0, sizeof(spy));
    ok &= sf_stream_key(&s, 0x09, true, 0) == 0 && sf_stream_key_chord(&s, SF_KEY_CHORD_ALT_TAB) == -4 &&
        spy.key_count == 1 && s.held_keys[9] == 0x8009;
    sf_stream_release_inputs(&s);
    memset(&spy, 0, sizeof(spy));
    const uint16_t invalid_keys[] = {0, 0x100, 0x8101, 0xFFFF, 0x8000};
    for (unsigned i = 0; i < sizeof(invalid_keys) / sizeof(invalid_keys[0]); ++i)
        ok &= sf_stream_key_stroke(&s, invalid_keys[i], 0) == -4;
    ok &= sf_stream_key_stroke(&s, 0x41, 0x10) == -4 && sf_stream_key_chord(&s, (SFHostKeyboardShortcut)99) == -4 && !spy.key_count;
    // Failed first admission consumes nothing; partial admission rolls back Alt.
    spy.failed_key_attempts = 1;
    ok &= sf_stream_key_chord(&s, SF_KEY_CHORD_ALT_TAB) == -31 && spy.key_count == 1 && !held_key_count(&s);
    memset(&spy, 0, sizeof(spy)); spy.failed_key_attempts = UINT64_C(1) << 1;
    ok &= sf_stream_key_chord(&s, SF_KEY_CHORD_ALT_TAB) == -31 && spy.key_count == 3 && !held_key_count(&s) &&
        spy.keys[2] == 0x8012 && spy.actions[2] == KEY_ACTION_UP;
    memset(&spy, 0, sizeof(spy)); spy.failed_key_attempts = (UINT64_C(1) << 2) | (UINT64_C(1) << 3);
    ok &= sf_stream_key_chord(&s, SF_KEY_CHORD_ALT_TAB) == -31 && spy.key_count == 4 && held_key_count(&s) == 2 &&
        s.held_keys[9] == 0x8009 && s.held_keys[0x12] == 0x8012;
    s.configuration.has_permissions = true; s.configuration.permissions = 0;
    sf_stream_release_inputs(&s); // Terminal cleanup remains possible after grant removal.
    ok &= !held_key_count(&s) && spy.key_count == 6;
    s.configuration.permissions = 0x1000;
    memset(&spy, 0, sizeof(spy));
    KeyboardStrokeRace race = { .stream = &s, .valid = true };
    pthread_t workers[2]; bool first_started = pthread_create(&workers[0], NULL, keyboard_stroke_worker, &race) == 0;
    bool second_started = first_started && pthread_create(&workers[1], NULL, keyboard_stroke_worker, &race) == 0;
    if (first_started) pthread_join(workers[0], NULL);
    if (second_started) pthread_join(workers[1], NULL);
    ok &= first_started && second_started && atomic_load(&race.valid) && spy.key_count == 160 && !held_key_count(&s);
    for (unsigned i = 0; i + 3 < spy.key_count; i += 4) {
        ok &= spy.keys[i] == 0x8012 && spy.keys[i + 1] == 0x8009 && spy.keys[i + 2] == 0x8009 && spy.keys[i + 3] == 0x8012 &&
            spy.actions[i] == KEY_ACTION_DOWN && spy.actions[i + 1] == KEY_ACTION_DOWN &&
            spy.actions[i + 2] == KEY_ACTION_UP && spy.actions[i + 3] == KEY_ACTION_UP;
    }
    atomic_store_explicit(&s.state, STOPPED, memory_order_release);
    unsigned keys_before = spy.key_count;
    ok &= sf_stream_text(&s, "", 0) == -1 && sf_stream_key_stroke(&s, 0x41, 0) == -1 &&
        sf_stream_key_chord(&s, SF_KEY_CHORD_WINDOWS) == -1 && spy.key_count == keys_before && !spy.text_count;
    pthread_mutex_destroy(&s.api_mutex);
    return ok;
}
typedef struct {
    uint8_t event;
    uint32_t id;
    float x, y, pressure, major, minor;
    uint16_t rotation;
} TouchWireEvent;
typedef struct {
    uint32_t features;
    unsigned feature_reads, count;
    int result;
    TouchWireEvent events[128];
} TouchWireSpy;
static uint32_t spy_host_features(SFStream *s) {
    TouchWireSpy *spy = s->context; ++spy->feature_reads; return spy->features;
}
static int spy_touch(SFStream *s, uint8_t event, uint32_t id, float x, float y, float pressure,
                     float major, float minor, uint16_t rotation) {
    TouchWireSpy *spy = s->context;
    if (spy->count >= 128) return -99;
    spy->events[spy->count++] = (TouchWireEvent) { event, id, x, y, pressure, major, minor, rotation };
    return spy->result;
}
static unsigned active_touch_count(SFStream *s) {
    unsigned count = 0;
    for (unsigned i = 0; i < MAX_TOUCH_CONTACTS; ++i) count += s->touch_contacts[i].active;
    return count;
}
bool sf_stream_validate_native_touch(void) {
    // Inject only common-c capability/sender calls. Public production admission,
    // wire mapping, registry and release_inputs execute unchanged without a host.
    TouchWireSpy spy = { .features = LI_FF_PEN_TOUCH_EVENTS };
    SFStream s = { .state = CREATED, .context = &spy, .host_features = spy_host_features, .send_touch = spy_touch };
    pthread_mutex_init(&s.api_mutex, NULL);
    bool ok = sf_stream_native_touch_availability(&s) == SF_NATIVE_TOUCH_NOT_STREAMING &&
        sf_stream_touch(&s, SF_TOUCH_DOWN, 1, 0.2f, 0.3f, 0) == -1 && !spy.feature_reads && !spy.count;
    atomic_store_explicit(&s.state, STREAMING, memory_order_release);
    spy.features = 0;
    ok &= sf_stream_native_touch_availability(&s) == SF_NATIVE_TOUCH_UNSUPPORTED &&
        sf_stream_touch(&s, SF_TOUCH_DOWN, 1, 0.2f, 0.3f, 0) == -3 && !spy.count && !active_touch_count(&s);
    spy.features = LI_FF_PEN_TOUCH_EVENTS;
    s.configuration.has_permissions = true;
    const uint32_t denied_permissions[] = { 0, 0x100, 0x400, 0x800, 0x1000 };
    for (unsigned i = 0; i < sizeof(denied_permissions) / sizeof(denied_permissions[0]); ++i) {
        s.configuration.permissions = denied_permissions[i];
        unsigned reads = spy.feature_reads;
        ok &= sf_stream_native_touch_availability(&s) == SF_NATIVE_TOUCH_DENIED &&
            sf_stream_touch(&s, SF_TOUCH_DOWN, 1, 0.2f, 0.3f, 0) == -2 && spy.feature_reads == reads && !spy.count;
    }
    s.configuration.permissions = TOUCH_PERMISSION;
    ok &= sf_stream_native_touch_availability(&s) == SF_NATIVE_TOUCH_SUPPORTED &&
        sf_stream_mouse_move(&s, 1, 1) == -2; // Native touch does not require the mouse grant.
    s.configuration.has_permissions = false; // Standard host without Apollo permission field.
    ok &= sf_stream_native_touch_availability(&s) == SF_NATIVE_TOUCH_SUPPORTED;
    const float invalid[] = { NAN, INFINITY, -INFINITY, -0.1f, 1.1f };
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
        ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, 1, invalid[i], 0.3f, 0) == -4 &&
            sf_stream_touch(&s, SF_TOUCH_DOWN, 1, 0.2f, invalid[i], 0) == -4 &&
            sf_stream_touch(&s, SF_TOUCH_DOWN, 1, 0.2f, 0.3f, invalid[i]) == -4;
    }
    ok &= sf_stream_touch(&s, (SFTouchEventPhase)99, 1, 0.2f, 0.3f, 0) == -4 && !spy.count && !active_touch_count(&s);
    ok &= sf_stream_touch(&s, SF_TOUCH_MOVE, 1, 0.2f, 0.3f, 0) == -4 &&
        sf_stream_touch(&s, SF_TOUCH_UP, 1, 0.2f, 0.3f, 0) == -4 &&
        sf_stream_touch(&s, SF_TOUCH_CANCEL, 1, 0, 0, 0) == -4 && !spy.count;
    ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, UINT32_MAX, 0, 1, 0) == 0 && active_touch_count(&s) == 1;
    ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, UINT32_MAX, 0, 1, 0) == -4 && spy.count == 1;
    ok &= sf_stream_touch(&s, SF_TOUCH_MOVE, UINT32_MAX, 1, 0, 1) == 0;
    ok &= sf_stream_touch(&s, SF_TOUCH_UP, UINT32_MAX, 1, 0, 0) == 0 && !active_touch_count(&s);
    ok &= spy.count == 3 && spy.events[0].event == LI_TOUCH_EVENT_DOWN && spy.events[1].event == LI_TOUCH_EVENT_MOVE &&
        spy.events[2].event == LI_TOUCH_EVENT_UP && spy.events[0].id == UINT32_MAX &&
        spy.events[0].x == 0 && spy.events[0].y == 1 && spy.events[0].pressure == 0 && spy.events[1].pressure == 1;
    ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, 0, 0.2f, 0.3f, 0) == 0 &&
        sf_stream_touch(&s, SF_TOUCH_CANCEL, 0, 0.4f, 0.5f, 1) == 0 && !active_touch_count(&s);
    ok &= spy.events[4].event == LI_TOUCH_EVENT_CANCEL && spy.events[4].id == 0 &&
        spy.events[4].x == 0 && spy.events[4].y == 0 && spy.events[4].pressure == 0;
    unsigned before = spy.count;
    spy.result = -17;
    ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, 17, 0.2f, 0.3f, 0) == -17 && !active_touch_count(&s);
    ok &= sf_stream_touch(&s, SF_TOUCH_UP, 17, 0.2f, 0.3f, 0) == -4 && spy.count == before + 1;
    spy.result = 0;
    for (unsigned i = 0; i < MAX_TOUCH_CONTACTS; ++i) ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, i, 0.2f, 0.3f, 0) == 0;
    before = spy.count;
    ok &= active_touch_count(&s) == MAX_TOUCH_CONTACTS && sf_stream_touch(&s, SF_TOUCH_DOWN, 17, 0.2f, 0.3f, 0) == -5 &&
        sf_stream_touch(&s, SF_TOUCH_UP, 17, 0.2f, 0.3f, 0) == -4 && spy.count == before;
    ok &= sf_stream_touch(&s, SF_TOUCH_UP, 5, 0.2f, 0.3f, 0) == 0 &&
        sf_stream_touch(&s, SF_TOUCH_DOWN, 17, 0.2f, 0.3f, 0) == 0 && active_touch_count(&s) == MAX_TOUCH_CONTACTS;
    // An accepted contact can still cancel after its permission is removed.
    s.configuration.has_permissions = true; s.configuration.permissions = 0;
    ok &= sf_stream_touch(&s, SF_TOUCH_MOVE, 0, 0.2f, 0.3f, 0) == -2;
    ok &= sf_stream_touch(&s, SF_TOUCH_UP, 0, 0.2f, 0.3f, 0) == 0 &&
        spy.events[spy.count - 1].event == LI_TOUCH_EVENT_CANCEL && active_touch_count(&s) == MAX_TOUCH_CONTACTS - 1;
    before = spy.count;
    sf_stream_release_inputs(&s);
    ok &= !active_touch_count(&s) && spy.count == before + 1 && spy.events[before].event == LI_TOUCH_EVENT_CANCEL_ALL;
    sf_stream_release_inputs(&s);
    ok &= spy.count == before + 1;
    s.configuration.permissions = TOUCH_PERMISSION;
    ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, 3, 0.2f, 0.3f, 0) == 0;
    spy.result = -18;
    ok &= sf_stream_touch(&s, SF_TOUCH_UP, 3, 0.2f, 0.3f, 0) == -18 && active_touch_count(&s) == 1;
    before = spy.count;
    sf_stream_release_inputs(&s);
    ok &= !active_touch_count(&s) && spy.count == before + 1 && spy.events[before].event == LI_TOUCH_EVENT_CANCEL_ALL;
    spy.result = 0;
    ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, 3, 0.2f, 0.3f, 0) == 0;
    spy.features = 0;
    ok &= sf_stream_touch(&s, SF_TOUCH_MOVE, 3, 0.2f, 0.3f, 0) == -3 &&
        sf_stream_touch(&s, SF_TOUCH_CANCEL, 3, 0, 0, 0) == 0 && !active_touch_count(&s);
    spy.features = LI_FF_PEN_TOUCH_EVENTS;
    ok &= sf_stream_touch(&s, SF_TOUCH_DOWN, 4, 0.2f, 0.3f, 0) == 0;
    sf_stream_release_inputs(&s); // Same cleanup runs under api_mutex before stop closes admission.
    atomic_store_explicit(&s.state, STOPPED, memory_order_release);
    before = spy.count; unsigned reads = spy.feature_reads;
    ok &= sf_stream_native_touch_availability(&s) == SF_NATIVE_TOUCH_NOT_STREAMING &&
        sf_stream_touch(&s, SF_TOUCH_DOWN, 4, 0.2f, 0.3f, 0) == -1 &&
        sf_stream_touch(&s, SF_TOUCH_UP, 4, 0.2f, 0.3f, 0) == -1 && !active_touch_count(&s) &&
        spy.count == before && spy.feature_reads == reads;
    for (unsigned i = 0; i < spy.count; ++i) {
        ok &= spy.events[i].major == 0 && spy.events[i].minor == 0 && spy.events[i].rotation == LI_ROT_UNKNOWN;
    }
    pthread_mutex_destroy(&s.api_mutex);
    return ok;
}
typedef struct { SFStream *stream; dispatch_semaphore_t ready, done; _Atomic bool valid; } CancelRace;
static void *cancellation_test_worker(void *context) {
    CancelRace *race = context;
    for (unsigned i = 0; i < 20000; ++i) {
        dispatch_semaphore_wait(race->ready, DISPATCH_TIME_FOREVER);
        sf_stream_cancel_start(race->stream);
        bool expected = i % 4 == 0;
        if (atomic_load_explicit(&ConnectionInterrupted, memory_order_acquire) != expected)
            atomic_store(&race->valid, false);
        dispatch_semaphore_signal(race->done);
    }
    // Unsynchronized cancellation races the writer's state publication below.
    for (unsigned i = 0; i < 100000; ++i) sf_stream_cancel_start(race->stream);
    return NULL;
}
bool sf_stream_validate_cancel_state_race(void) {
    // No host/socket use: exercise production cancel against atomic lifecycle states.
    SFStream s = {0}; pthread_mutex_init(&s.api_mutex, NULL);
    CancelRace race = { .stream = &s, .ready = dispatch_semaphore_create(0), .done = dispatch_semaphore_create(0), .valid = true };
    pthread_mutex_lock(&active_mutex);
    if (active_stream) { pthread_mutex_unlock(&active_mutex); pthread_mutex_destroy(&s.api_mutex); return false; }
    active_stream = &s; pthread_mutex_unlock(&active_mutex);
    pthread_t thread;
    if (pthread_create(&thread, NULL, cancellation_test_worker, &race)) {
        pthread_mutex_lock(&active_mutex); active_stream = NULL; pthread_mutex_unlock(&active_mutex);
        dispatch_release(race.ready); dispatch_release(race.done); pthread_mutex_destroy(&s.api_mutex); return false;
    }
    int phases[] = { STARTING, STREAMING, STOPPING, STOPPED };
    for (unsigned i = 0; i < 20000; ++i) {
        pthread_mutex_lock(&s.api_mutex);
        atomic_store_explicit(&s.state, phases[i % 4], memory_order_release);
        atomic_store_explicit(&ConnectionInterrupted, false, memory_order_release);
        pthread_mutex_unlock(&s.api_mutex);
        dispatch_semaphore_signal(race.ready); dispatch_semaphore_wait(race.done, DISPATCH_TIME_FOREVER);
    }
    for (unsigned i = 0; i < 100000; ++i) {
        pthread_mutex_lock(&s.api_mutex);
        atomic_store_explicit(&s.state, phases[i % 4], memory_order_release);
        atomic_store_explicit(&ConnectionInterrupted, false, memory_order_release);
        pthread_mutex_unlock(&s.api_mutex);
    }
    pthread_join(thread, NULL);
    pthread_mutex_lock(&active_mutex); active_stream = NULL; pthread_mutex_unlock(&active_mutex);
    bool valid = atomic_load(&race.valid);
    dispatch_release(race.ready); dispatch_release(race.done); pthread_mutex_destroy(&s.api_mutex);
    return valid;
}

typedef struct { SFStream *stream; _Atomic bool done, valid; } TelemetryRace;
static void *telemetry_test_reader(void *context) {
    TelemetryRace *race = context; uint64_t previous = 0;
    do {
        SFVideoTransportStatistics value = video_telemetry_snapshot(race->stream);
        if (value.acquired_frames < previous || value.host_processing_latency.sample_count > TIMING_WINDOW ||
            value.host_processing_latency.total_us != value.host_processing_latency.sample_count * 100 ||
            value.acquired_bytes != value.acquired_frames * 6)
            atomic_store(&race->valid, false);
        previous = value.acquired_frames;
    } while (!atomic_load(&race->done));
    return NULL;
}
bool sf_stream_validate_video_telemetry(void) {
    SFStream s = {0}; pthread_mutex_init(&s.telemetry_mutex, NULL);
    PltGetMicroseconds();
    SFVideoTransportStatistics v = video_telemetry_snapshot(&s);
    bool valid = !v.acquired_frames && !v.host_processing_latency.sample_count && !v.frame_arrival_sample_count;
    DECODE_UNIT du = {.frameNumber = 1, .fullLength = 6, .frameHostProcessingLatency = 123,
        .receiveTimeUs = 1000000, .enqueueTimeUs = 1000500, .rtpTimestamp = UINT32_MAX - 749};
    record_video_telemetry(&s, &du);
    du.frameNumber = 2; du.frameHostProcessingLatency = 87; du.receiveTimeUs = 1020000;
    du.enqueueTimeUs = 1021500; du.rtpTimestamp += 1500; // Valid 90 kHz wraparound.
    record_video_telemetry(&s, &du);
    v = video_telemetry_snapshot(&s);
    valid = valid && v.acquired_frames == 2 && v.acquired_bytes == 12 &&
        v.host_processing_latency.sample_count == 2 && v.host_processing_latency.minimum_us == 8700 &&
        v.host_processing_latency.maximum_us == 12300 && v.host_processing_latency.total_us == 21000 &&
        v.reassembly_time.sample_count == 2 && v.reassembly_time.minimum_us == 500 &&
        v.reassembly_time.maximum_us == 1500 && v.reassembly_time.total_us == 2000 &&
        v.frame_arrival_sample_count == 1 && fabs(v.frame_arrival_jitter_us - 208.3333333333333) < 0.000001 &&
        v.last_receive_uptime_ns - v.first_receive_uptime_ns == 20000000;
    du.frameHostProcessingLatency = 0; du.receiveTimeUs = du.enqueueTimeUs = 0; du.rtpTimestamp = 0;
    record_video_telemetry(&s, &du); // Absent host time and arrival timestamps do not become zero samples.
    du.receiveTimeUs = 1040000; du.enqueueTimeUs = 1039999;
    record_video_telemetry(&s, &du); // Invalid enqueue order and absent RTP timestamp do not enter summaries.
    du.receiveTimeUs = 1060000; du.enqueueTimeUs = 1059999;
    record_video_telemetry(&s, &du); // Old hosts with constant zero RTP timestamps have no jitter samples.
    v = video_telemetry_snapshot(&s);
    valid = valid && v.acquired_frames == 5 && v.host_processing_latency.sample_count == 2 &&
        v.reassembly_time.sample_count == 2 && v.frame_arrival_sample_count == 1;
    memset(&s.host_timings, 0, sizeof(s.host_timings));
    for (unsigned i = 1; i <= 1500; ++i) { du.frameHostProcessingLatency = i; record_video_telemetry(&s, &du); }
    v = video_telemetry_snapshot(&s);
    valid = valid && v.host_processing_latency.sample_count == TIMING_WINDOW &&
        v.host_processing_latency.minimum_us == 47700 && v.host_processing_latency.maximum_us == 150000 &&
        v.host_processing_latency.total_us == 98850 * (uint64_t)TIMING_WINDOW;
    memset(&s.telemetry, 0, sizeof(s.telemetry)); memset(&s.host_timings, 0, sizeof(s.host_timings));
    memset(&s.reassembly_timings, 0, sizeof(s.reassembly_timings));
    s.previous_receive_us = 0; s.previous_rtp_timestamp = 0;
    TelemetryRace race = {.stream = &s, .valid = true}; pthread_t reader;
    if (pthread_create(&reader, NULL, telemetry_test_reader, &race)) { pthread_mutex_destroy(&s.telemetry_mutex); return false; }
    du.frameHostProcessingLatency = 1; du.receiveTimeUs = du.enqueueTimeUs = 0;
    for (unsigned i = 0; i < 100000; ++i) record_video_telemetry(&s, &du);
    atomic_store(&race.done, true); pthread_join(reader, NULL);
    v = video_telemetry_snapshot(&s);
    valid = valid && atomic_load(&race.valid) && v.acquired_frames == 100000 &&
        v.host_processing_latency.sample_count == TIMING_WINDOW && !v.reassembly_time.sample_count &&
        !v.frame_arrival_sample_count;
    pthread_mutex_destroy(&s.telemetry_mutex);
    return valid;
}

typedef struct {
    unsigned motions, batteries, attributes, events, payloads, reject_motions;
    uint8_t index, type, state, percent; float x, y, z;
    LI_STEAM_CONTROLLER_ATTRIBUTES last;
    int kind, a, b, c; uint8_t bytes[32]; size_t length;
} ControllerExtensionSpy;
static int spy_motion(SFStream *s, uint8_t index, uint8_t type, float x, float y, float z) {
    ControllerExtensionSpy *spy = s->context;
    if (spy->reject_motions) { --spy->reject_motions; return -1; }  // input queue full or not admitted
    ++spy->motions;
    spy->index = index; spy->type = type; spy->x = x; spy->y = y; spy->z = z; return 0;
}
static int spy_battery(SFStream *s, uint8_t index, uint8_t state, uint8_t percent) {
    ControllerExtensionSpy *spy = s->context; ++spy->batteries;
    spy->index = index; spy->state = state; spy->percent = percent; return 0;
}
static int spy_attributes(SFStream *s, uint8_t index, const LI_STEAM_CONTROLLER_ATTRIBUTES *a) {
    ControllerExtensionSpy *spy = s->context; ++spy->attributes; spy->index = index; spy->last = *a; return 0;
}
static void spy_event(void *context, int kind, int a, int b, int c, const char *message) {
    (void)message; ControllerExtensionSpy *spy = context; ++spy->events; spy->kind = kind; spy->a = a; spy->b = b; spy->c = c;
}
static void spy_payload(void *context, int kind, int controller, int command, const uint8_t *bytes, size_t length) {
    ControllerExtensionSpy *spy = context; ++spy->payloads;
    spy->kind = kind; spy->a = controller; spy->b = command; spy->length = length;
    memcpy(spy->bytes, bytes, length < sizeof(spy->bytes) ? length : sizeof(spy->bytes));
}
bool sf_stream_validate_controller_extensions(void) {
    // Standalone deterministic harness only: no live session may be active.
    pthread_mutex_lock(&active_mutex);
    if (active_stream) { pthread_mutex_unlock(&active_mutex); return false; }
    pthread_mutex_unlock(&active_mutex);
    ControllerExtensionSpy spy = {0};
    SFStream s = { .state = CREATED, .context = &spy, .send_motion = spy_motion, .send_battery = spy_battery,
        .send_steam_attributes = spy_attributes, .send_touch = spy_touch };
    s.callbacks.event = spy_event; s.callbacks.payload = spy_payload;
    pthread_mutex_init(&s.api_mutex, NULL);
    bool ok = true;

    // Host-to-client callbacks reach only the active stream, with exact bytes.
    const uint8_t haptic[4] = { 0x85, 0, 0x0c, 0 }, triples[6] = { 30, 1, 0, 76, 4, 0 };
    steam_haptic(2, 4, haptic); motion_state(1, LI_MOTION_TYPE_GYRO, 250);
    ok &= !spy.payloads && !spy.events;
    pthread_mutex_lock(&active_mutex); active_stream = &s; pthread_mutex_unlock(&active_mutex);
    motion_state(1, LI_MOTION_TYPE_GYRO, 250);
    ok &= spy.events == 1 && spy.kind == SF_MOTION_STATE && spy.a == 1 && spy.b == LI_MOTION_TYPE_GYRO && spy.c == 250;
    steam_haptic(2, 4, haptic);
    ok &= spy.payloads == 1 && spy.kind == SF_STEAM_HAPTIC && spy.a == 2 && spy.b == 0x85 && spy.length == 4 && !memcmp(spy.bytes, haptic, 4);
    steam_settings(3, 0x87, 2, triples);
    ok &= spy.payloads == 2 && spy.kind == SF_STEAM_SETTINGS && spy.a == 3 && spy.b == 0x87 && spy.length == 6 && !memcmp(spy.bytes, triples, 6);
    // Light color packs into one event; trigger effects copy both fixed payloads in wire order.
    controller_led(1, 0x12, 0x34, 0xFE);
    ok &= spy.events == 2 && spy.kind == SF_CONTROLLER_LED && spy.a == 1 && spy.b == 0x1234FE && spy.c == 0;
    uint8_t left[DS_EFFECT_PAYLOAD_SIZE] = { 0x44, 0, 4 }, right[DS_EFFECT_PAYLOAD_SIZE] = { 0xF8, 3, 0, 0xFE, 0xFF, 0x3F, 0, 0, 0, 9 };
    const uint8_t effects[22] = { 0x25, 0x44, 0, 4, 0, 0, 0, 0, 0, 0, 0,
                                  0x21, 0xF8, 3, 0, 0xFE, 0xFF, 0x3F, 0, 0, 0, 9 };
    adaptive_triggers(2, DS_EFFECT_LEFT_TRIGGER | DS_EFFECT_RIGHT_TRIGGER, 0x25, 0x21, left, right);
    ok &= spy.payloads == 3 && spy.kind == SF_ADAPTIVE_TRIGGERS && spy.a == 2 && spy.b == 0x0C && spy.length == 22 &&
        !memcmp(spy.bytes, effects, 22);
    s.callbacks.payload = NULL;
    steam_haptic(2, 4, haptic);
    ok &= spy.payloads == 3;
    pthread_mutex_lock(&active_mutex); active_stream = NULL; pthread_mutex_unlock(&active_mutex);
    s.callbacks.payload = spy_payload;
    steam_settings(3, 0x87, 2, triples);
    adaptive_triggers(2, DS_EFFECT_LEFT_TRIGGER, 0x25, 0x21, left, right); controller_led(1, 1, 2, 3);
    ok &= spy.payloads == 3 && spy.events == 2;

    // Client-to-host sends: streaming, the controller permission, valid values, an announced slot.
    SFSteamControllerAttributes attributes = { .transport = LI_SCATTR_TRANSPORT_BLE,
        .valid_mask = LI_SCATTR_FIRMWARE_BUILD_TIME | LI_SCATTR_SERIALS, .firmware_build_time = 7 };
    memcpy(attributes.unit_serial, "FXA1", 4); memcpy(attributes.board_serial, "MXA2", 4);
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_GYRO, 1, 2, 3) == -1 && !spy.motions;
    atomic_store_explicit(&s.state, STREAMING, memory_order_release);
    s.configuration.has_permissions = true; s.configuration.permissions = 0x800;
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_GYRO, 1, 2, 3) == -2 &&
        sf_stream_controller_battery(&s, 2, LI_BATTERY_STATE_CHARGING, 50) == -2 &&
        sf_stream_controller_steam_attributes(&s, 2, &attributes) == -2;
    s.configuration.permissions = 0x100;
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_GYRO, 1, 2, 3) == -1 &&
        sf_stream_controller_battery(&s, 2, LI_BATTERY_STATE_CHARGING, 50) == -1 &&
        sf_stream_controller_steam_attributes(&s, 2, &attributes) == -1 && !spy.motions && !spy.batteries && !spy.attributes;
    s.controller_mask = 1u << 2;
    ok &= sf_stream_controller_motion(&s, 16, LI_MOTION_TYPE_GYRO, 1, 2, 3) == -1 &&
        sf_stream_controller_motion(&s, 2, 3, 1, 2, 3) == -1 &&
        sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_ACCEL, NAN, 0, 0) == -1 &&
        sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_ACCEL, 0, INFINITY, 0) == -1 &&
        sf_stream_controller_battery(&s, 2, LI_BATTERY_STATE_FULL + 1, 50) == -1 &&
        sf_stream_controller_battery(&s, 2, LI_BATTERY_STATE_FULL, 101) == -1 &&
        sf_stream_controller_steam_attributes(&s, 2, NULL) == -1;
    attributes.transport = LI_SCATTR_TRANSPORT_PUCK + 1;
    ok &= sf_stream_controller_steam_attributes(&s, 2, &attributes) == -1 && !spy.motions && !spy.batteries && !spy.attributes;
    attributes.transport = LI_SCATTR_TRANSPORT_BLE;
    ok &= sf_stream_controller_battery(&s, 2, LI_BATTERY_STATE_UNKNOWN, LI_BATTERY_PERCENTAGE_UNKNOWN) == 0 &&
        spy.batteries == 1 && spy.state == LI_BATTERY_STATE_UNKNOWN && spy.percent == LI_BATTERY_PERCENTAGE_UNKNOWN;
    ok &= sf_stream_controller_steam_attributes(&s, 2, &attributes) == 0 && spy.attributes == 1 &&
        spy.last.transport == LI_SCATTR_TRANSPORT_BLE && spy.last.validMask == (LI_SCATTR_FIRMWARE_BUILD_TIME | LI_SCATTR_SERIALS) &&
        spy.last.firmwareBuildTime == 7 && !memcmp(spy.last.unitSerial, "FXA1\0", 5) && !memcmp(spy.last.boardSerial, "MXA2\0", 5) &&
        !spy.last.reserved[0] && !spy.last.reserved[1];

    // A nonzero gyro is owed one zero sample on release; accelerometer samples never are.
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_ACCEL, 0, 9.8f, 0) == 0 && !s.gyro_mask;
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_GYRO, 1, 2, 3) == 0 && s.gyro_mask == (1u << 2);
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_GYRO, 0, 0, 0) == 0 && !s.gyro_mask;
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_GYRO, 4, 5, 6) == 0 && s.gyro_mask == (1u << 2);
    unsigned before = spy.motions;
    sf_stream_release_inputs(&s);
    ok &= spy.motions == before + 1 && spy.index == 2 && spy.type == LI_MOTION_TYPE_GYRO &&
        spy.x == 0 && spy.y == 0 && spy.z == 0 && !s.gyro_mask && s.controller_mask == (1u << 2);
    sf_stream_release_inputs(&s);
    ok &= spy.motions == before + 1;

    // QA F8: a rejected terminal zero keeps ownership until a retry succeeds.
    s.controller_mask = 1u << 2;
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_GYRO, 7, 8, 9) == 0 && s.gyro_mask == (1u << 2);
    before = spy.motions;
    spy.reject_motions = 1;
    // QA Q4: the caller learns the zero is still owed, so it can retry or fail the stream.
    ok &= sf_stream_release_inputs(&s) == (1u << 2);
    ok &= spy.motions == before && s.gyro_mask == (1u << 2) && s.controller_mask == (1u << 2);
    ok &= sf_stream_release_inputs(&s) == 0;
    ok &= spy.motions == before + 1 && spy.index == 2 && spy.x == 0 && spy.y == 0 && spy.z == 0 && !s.gyro_mask;
    ok &= sf_stream_release_inputs(&s) == 0;
    ok &= spy.motions == before + 1;
    // An input release (focus loss) keeps the controller attached: once input resumes, its
    // motion is admitted again without a new arrival.
    ok &= sf_stream_controller_motion(&s, 2, LI_MOTION_TYPE_ACCEL, 0, 9.8f, 0) == 0 && spy.motions == before + 2;
    pthread_mutex_destroy(&s.api_mutex);
    return ok;
}
