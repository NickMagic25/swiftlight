#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "AudioRing.h"
#ifdef __cplusplus
extern "C" {
#endif
typedef struct SFStream SFStream;
// IF_NAMESIZE on Apple platforms, including the terminating NUL.
enum { SF_INTERFACE_NAME_SIZE = 16 };
typedef struct {
    const char *address, *app_version, *gfe_version, *rtsp_url;
    uint32_t server_codec_support, video_formats;
    int width, height, fps, bitrate_kbps;
    uint8_t input_key[16];
    uint32_t input_key_id;
    bool hdr;
    bool has_permissions;
    uint32_t permissions;
    int display_refresh_rate_x100;
    int audio_channels;
    bool spatial_audio;
    // Opt-in: classify the name-resolution stage's own candidates (see SFRouteDiagnostics).
    bool route_diagnostics;
    // SF_ROUTE_POLICY_*: the order in which name resolution tests candidates.
    uint8_t route_policy;
    // Nonzero: bind every common-c socket of this stream (TCP, UDP and both ENet hosts)
    // to this interface, checked against bound_interface_name. A socket that cannot be
    // bound fails instead of using another route. Zero: ordinary system routing.
    uint32_t bound_interface_index;
    char bound_interface_name[SF_INTERFACE_NAME_SIZE];
} SFStreamConfiguration;
enum {
    // Resolver order (the default).
    SF_ROUTE_POLICY_SYSTEM_ORDER = 0,
    // Experimental: TCP-test candidates whose route leaves through a wired interface
    // first, then the rest; the existing tests, timeouts and first success still decide.
    // With no reachable wired candidate this is resolver order. It cannot move a
    // candidate the system routes over another interface onto a wired one.
    SF_ROUTE_POLICY_WIRED_FIRST = 1,
    // TCP-test IPv4 candidates first, then the rest (IPv6 stays a fallback), each group
    // in resolver order under the same tests, timeouts and first-success rule.
    SF_ROUTE_POLICY_IPV4_FIRST = 2
};
typedef struct { uint32_t format; int width, height, fps; } SFVideoDescription;
enum { SF_VIDEO_FRAGMENT_DATA = 0, SF_VIDEO_FRAGMENT_LOST = 1, SF_VIDEO_FRAGMENT_RECORD_START = 2 };
typedef struct {
    uint32_t offset, length, kind;
} SFVideoFragment;
typedef struct {
    // Chromaticity coordinates use units of 1/50000, matching the host protocol.
    uint16_t red_x, red_y, green_x, green_y, blue_x, blue_y, white_x, white_y;
    uint16_t max_display_luminance, min_display_luminance;
    uint16_t max_content_light_level, max_frame_average_light_level, max_full_frame_luminance;
} SFHDRMetadata;
typedef struct {
    const uint8_t *bytes;
    size_t length;
    uint64_t frame_id, receive_time_us, enqueue_time_us, presentation_time_us;
    uint32_t rtp_timestamp;
    uint64_t receive_uptime_ns, enqueue_uptime_ns;
    // All milestones are in CLOCK_UPTIME_RAW, with zero meaning unavailable.
    // Last-required is the accepted packet's userspace RTP-queue entry time,
    // including parity when FEC recovers data; unavailable for partial frames.
    uint64_t last_required_packet_uptime_ns, fec_ready_uptime_ns, queue_offer_uptime_ns;
    // Pull-worker callback handoff, after validation and flattening the AU.
    uint64_t transport_handoff_uptime_ns;
    // Exact depacketized AU bytes, excluding RTP/FEC/header overhead. Partial
    // frames include zero-filled loss placeholders, identified by the flag.
    uint64_t payload_bytes;
    bool transport_partial;
    // Tenths of a millisecond. Zero means unavailable/repeated frame, not zero latency.
    uint16_t host_processing_latency_tenths_ms;
    bool is_idr;
    // PyroWave: every RTP payload boundary, including zero-filled lost payloads.
    // Both arrays and bytes are borrowed only until the synchronous callback returns.
    const SFVideoFragment *pyrowave_fragments;
    size_t pyrowave_fragment_count;
    uint16_t pyrowave_critical_packets;
    bool hdr_active, hdr_metadata_valid;
    // Immutable control snapshot captured when this decode unit was assembled.
    SFHDRMetadata hdr_metadata;
} SFVideoFrame;
enum { SF_STAGE = 1, SF_STARTED, SF_TERMINATED, SF_FAILED, SF_QUALITY, SF_HDR, SF_AUDIO_ERROR, SF_RUMBLE,
       // a = controller, b = motion type (1 accel, 2 gyro), c = requested rate in Hz (0 stops).
       SF_MOTION_STATE,
       // Payload events (Vibepollo Steam Controller extension): a bounded borrowed byte copy.
       SF_STEAM_HAPTIC, SF_STEAM_SETTINGS,
       // a = controller, b = left trigger motor, c = right trigger motor (0...65535; both 0 stops).
       SF_RUMBLE_TRIGGERS,
       // a = controller, b = 0xRRGGBB light color.
       SF_CONTROLLER_LED,
       // Payload event: command = DS_EFFECT_* validity flags (0x04 right, 0x08 left), bytes =
       // left type, left 10-byte payload, right type, right 10-byte payload (22 bytes).
       SF_ADAPTIVE_TRIGGERS };
typedef struct {
    int (*setup)(void *context, const SFVideoDescription *description);
    // Called on the serialized pull worker. Bytes are borrowed until return.
    // Return 0 only once the required decoder owns compressed input; -1 requests IDR.
    int (*video)(void *context, const SFVideoFrame *frame);
    // Event callbacks may arrive on common-c worker threads. Never call stop/destroy inline.
    void (*event)(void *context, int kind, int a, int b, int c, const char *message);
    // SF_STEAM_HAPTIC: command = report id, bytes = the whole output report (2...12 bytes).
    // SF_STEAM_SETTINGS: command = 0x87 or 0x8E, bytes = count (id, lo, hi) triples.
    // Bytes are borrowed until return. Same threading rules as event.
    void (*payload)(void *context, int kind, int controller, int command, const uint8_t *bytes, size_t length);
} SFStreamCallbacks;
SFStream *sf_stream_create(const SFStreamConfiguration *configuration, SFStreamCallbacks callbacks, void *context);
// Start and stop must be serialized by the owner; common-c supports one global session.
int sf_stream_start(SFStream *stream);
void sf_stream_cancel_start(SFStream *stream);
void sf_stream_stop(SFStream *stream);
void sf_stream_destroy(SFStream *stream);
void sf_stream_request_idr(SFStream *stream);
/// Returns the controller indices whose gyro zero the input queue rejected (still owed), or 0.
uint16_t sf_stream_release_inputs(SFStream *stream);
typedef enum {
    SF_NATIVE_TOUCH_SUPPORTED = 0, SF_NATIVE_TOUCH_UNSUPPORTED = 1,
    SF_NATIVE_TOUCH_DENIED = 2, SF_NATIVE_TOUCH_NOT_STREAMING = 3
} SFNativeTouchAvailability;
// Bridge phases are independent of common-c's protocol event constants.
typedef enum {
    SF_TOUCH_DOWN = 0, SF_TOUCH_MOVE = 1, SF_TOUCH_UP = 2, SF_TOUCH_CANCEL = 3
} SFTouchEventPhase;
SFNativeTouchAvailability sf_stream_native_touch_availability(SFStream *stream);
// 0 means enqueued; -1 inactive, -2 denied, -3 unsupported, -4 invalid or
// stale contact, -5 contact capacity. Other common-c enqueue errors propagate.
// Positions/pressure must be finite normalized values. Only accepted down
// events own a slot; release_inputs also cancels all accepted native contacts.
int sf_stream_touch(SFStream *, SFTouchEventPhase, uint32_t id, float x, float y, float pressure);
int sf_stream_mouse_move(SFStream *, int16_t dx, int16_t dy);
int sf_stream_mouse_position(SFStream *, int16_t x, int16_t y, int16_t width, int16_t height);
int sf_stream_mouse_button(SFStream *, int button, bool pressed);
int sf_stream_key(SFStream *, uint16_t key, bool pressed, uint8_t modifiers);
enum { SF_MAX_UTF8_TEXT_BYTES = 4096 };
// Text is borrowed only until return. Invalid UTF-8, embedded NUL or an
// oversized payload returns -4. All sends require active keyboard admission.
int sf_stream_text(SFStream *, const char *text, size_t length);
// Sends one normalized Win32 VK with requested modifiers as an atomic down/up
// gesture. The VK may already carry 0x8000; modifier bits are Shift/Ctrl/Alt/Meta.
// Physical modifiers remain held; failed releases remain owned for cleanup.
int sf_stream_key_stroke(SFStream *, uint16_t key, uint8_t modifiers);
typedef enum {
    SF_KEY_CHORD_WINDOWS = 0, SF_KEY_CHORD_ALT_TAB = 1, SF_KEY_CHORD_ALT_F4 = 2,
    SF_KEY_CHORD_BACKSPACE = 3, SF_KEY_CHORD_ENTER = 4
} SFHostKeyboardShortcut;
// Down/up transaction under the input mutex; preexisting held modifier keys
// remain held. A held primary key/invalid shortcut returns -4. Queue errors
// propagate after rollback; failed releases remain owned for input cleanup.
int sf_stream_key_chord(SFStream *, SFHostKeyboardShortcut);
int sf_stream_scroll(SFStream *, int16_t vertical, int16_t horizontal);
bool sf_stream_controller_available(SFStream *);
int sf_stream_controller_arrival(SFStream *, uint8_t index, uint16_t mask, uint8_t type,
                                 uint32_t supported_buttons, uint16_t capabilities);
int sf_stream_controller_touch(SFStream *, uint8_t index, uint8_t phase, uint8_t pad, uint32_t finger,
                               float x, float y, float pressure);
int sf_stream_controller(SFStream *, uint8_t index, uint16_t active_mask, uint32_t buttons,
                         uint8_t left_trigger, uint8_t right_trigger,
                         int16_t left_x, int16_t left_y, int16_t right_x, int16_t right_y);
// Motion: accel in m/s^2 including gravity, gyro in deg/s (type 1 accel, 2 gyro).
// Battery: common-c LI_BATTERY_STATE_* and percent 0...100 or 0xFF unknown.
// All require an announced controller at index; -1 otherwise.
int sf_stream_controller_motion(SFStream *, uint8_t index, uint8_t type, float x, float y, float z);
int sf_stream_controller_battery(SFStream *, uint8_t index, uint8_t state, uint8_t percent);
typedef struct {
    uint8_t transport, valid_mask;
    uint32_t firmware_build_time, bootloader_build_time, board_revision, capabilities;
    uint32_t radio_firmware_build_time, dongle_firmware_build_time;
    char build_id[16], unit_serial[16], board_serial[16];
} SFSteamControllerAttributes;
// Vibepollo extension. Only for a controller announced as LI_CTYPE_STEAM with 0x4000.
int sf_stream_controller_steam_attributes(SFStream *, uint8_t index, const SFSteamControllerAttributes *);
typedef struct {
    uint64_t sample_count, minimum_us, maximum_us, total_us;
} SFTimingSummary;
typedef struct {
    // RTP reassembly outcomes, before depacketizer recovery or local decode-queue drops.
    uint64_t received_frames, network_lost_frames;
    // Decode units acquired by the pull worker, and their declared compressed payload bytes.
    uint64_t acquired_frames, acquired_bytes;
    // Unadmitted independent PyroWave AUs replaced locally by newer queued AUs.
    // These remain acquired units and never increment network_lost_frames.
    uint64_t compressed_stale_skips;
    uint64_t first_receive_uptime_ns, last_receive_uptime_ns;
    SFTimingSummary host_processing_latency, reassembly_time;
    uint64_t frame_arrival_sample_count;
    double frame_arrival_jitter_us;
} SFVideoTransportStatistics;
typedef struct {
    bool rtt_available;
    uint32_t rtt_ms, rtt_variance_ms;
    int pending_video_frames, pending_audio_ms;
    uint64_t audio_queued_frames, audio_underrun_frames, audio_overrun_frames;
    char local_address[128], interface_name[64];
    SFVideoTransportStatistics video;
} SFTransportDiagnostics;
bool sf_stream_diagnostics(SFStream *stream, SFTransportDiagnostics *diagnostics);

// Route-selection classes for one start attempt, observed at common-c's own
// resolution and TCP-test points. Values mirror common-c's LI_ROUTE_* constants;
// interface classes are derived here from scoped IPv6 candidates. No names,
// addresses, scope indexes, ports or error codes are carried.
enum { SF_ROUTE_MAX_PASSES = 6, SF_ROUTE_MAX_CANDIDATES = 8 };
enum {
    SF_ROUTE_INTERFACE_UNSCOPED = 0, SF_ROUTE_INTERFACE_WIRED = 1, SF_ROUTE_INTERFACE_WIFI = 2,
    SF_ROUTE_INTERFACE_CELLULAR = 3, SF_ROUTE_INTERFACE_LOOPBACK = 4, SF_ROUTE_INTERFACE_OTHER = 5,
    SF_ROUTE_INTERFACE_UNKNOWN = 6
};
// Egress mirrors LI_ROUTE_EGRESS_*: evaluated only while a route policy is active.
enum { SF_ROUTE_EGRESS_NOT_EVALUATED = 0, SF_ROUTE_EGRESS_WIRED = 1, SF_ROUTE_EGRESS_OTHER = 2, SF_ROUTE_EGRESS_UNKNOWN = 3 };
// Whether an up, running interface with an address classified wired existed at the start.
enum { SF_ROUTE_WIRED_NOT_EVALUATED = 0, SF_ROUTE_WIRED_PRESENT = 1, SF_ROUTE_WIRED_ABSENT = 2 };
typedef struct {
    uint8_t family, kind, outcome, interface_class;
    uint8_t egress;      // SF_ROUTE_EGRESS_*
    uint8_t test_order;  // 1-based order tested or kept untested, 0 if neither
} SFRouteCandidate;
typedef struct {
    uint8_t port_category, requested_family, result, candidates_recorded;
    uint16_t candidate_total, selected_position;
    uint8_t policy;      // SF_ROUTE_POLICY_* applied to this pass
    SFRouteCandidate candidates[SF_ROUTE_MAX_CANDIDATES];
} SFRoutePass;
// The same start's video RTP receive buffer, recorded once when that socket is bound.
// Bytes as setsockopt/getsockopt(SO_RCVBUF) report them; mirrors LI_RECEIVE_BUFFER_*.
enum { SF_RECEIVE_BUFFER_NOT_REACHED = 0, SF_RECEIVE_BUFFER_MEASURED = 1, SF_RECEIVE_BUFFER_BIND_FAILED = 2,
       SF_RECEIVE_BUFFER_QUERY_FAILED = 3 };
typedef struct {
    uint8_t state;
    bool accepted;          // setsockopt accepted accepted_size
    int32_t requested, accepted_size, granted;
} SFReceiveBuffer;
typedef struct {
    uint8_t input_kind, stage, pass_total, passes_recorded;
    SFRoutePass passes[SF_ROUTE_MAX_PASSES];
    bool selected_available;
    SFRouteCandidate selected;
    uint8_t wired_interface; // SF_ROUTE_WIRED_*
    SFReceiveBuffer video_receive_buffer;
} SFRouteDiagnostics;
#ifdef LC_ROUTE_DIAGNOSTICS_SELF_TEST
// Test-only: replaces the interface-index classifier (SF_ROUTE_INTERFACE_*); NULL restores it.
void sf_route_self_test_set_interface_classifier(uint8_t (*classify)(uint32_t index));
#endif
// What sf_stream_route_diagnostics could copy at the moment of the call.
enum {
    // Not opted in, or no start of this stream entered common-c's collection.
    SF_ROUTE_STATE_NONE = 0,
    // An opted-in start is running and nothing is captured yet. It may still be
    // resolving and testing candidates, or already past resolution in a later stage.
    SF_ROUTE_STATE_IN_PROGRESS = 1,
    // The start's record: captured when a stage fails (before the failure event is
    // emitted) and again when the start returns. Later reads keep returning it.
    SF_ROUTE_STATE_CAPTURED = 2
};
// Copies the record only in the CAPTURED state; otherwise zeroes it. A snapshot: a
// start still in progress completes into this stream later, never into a copy taken.
int sf_stream_route_diagnostics(SFStream *stream, SFRouteDiagnostics *diagnostics);
// The interface binding of one stream's connection. Mirrors common-c's
// LI_BOUND_INTERFACE_STATUS, without the interface's name or index.
enum {
    SF_BOUND_NOT_REQUESTED = 0, // the configuration had no bound interface
    SF_BOUND_ACTIVE = 1,        // set for the start; counts are sockets actually bound
    SF_BOUND_REFUSED = 2        // the interface no longer had that name and index: not started
};
enum {
    SF_BOUND_FAILURE_NONE = 0, SF_BOUND_FAILURE_INTERFACE_GONE = 1, SF_BOUND_FAILURE_INTERFACE_CHANGED = 2,
    SF_BOUND_FAILURE_OPTION = 3, SF_BOUND_FAILURE_UNSUPPORTED = 4
};
typedef struct {
    uint8_t state;          // SF_BOUND_*
    uint8_t first_failure;  // SF_BOUND_FAILURE_*
    uint32_t tcp_sockets, udp_sockets, enet_sockets, failures;
} SFBoundInterfaceStatus;
// Copies the stream's latest binding status: taken when its start returns and again
// when its connection stops. Zeroed (NOT_REQUESTED) before any start.
void sf_stream_bound_interface_status(SFStream *stream, SFBoundInterfaceStatus *status);

// Wired reachability probe for one host, independent of any stream.
//
// Lists up, running interfaces whose functional type is wired and that hold an address,
// resolves host with the system resolver, and TCP-connects to port from sockets bound
// (IP_BOUND_IF/IPV6_BOUND_IF) to each wired interface that can carry that address: a
// scoped IPv6 address only on its own interface, other addresses on wired interfaces
// with an address of the same family. All connects run concurrently and are closed
// without sending data. Reachable routes are returned in resolver order, then interface
// order, at most one per address. A connect proves TCP reachability over that interface
// only; it does not authenticate the host.
//
// Bounded by timeout_ms after resolution (the system resolver keeps its own limits).
// Signal cancel from any thread to end the connect wait early; NULL means none.
enum { SF_WIRED_ROUTE_MAX = 8, SF_WIRED_ADDRESS_SIZE = 64 };
enum {
    SF_WIRED_PROBE_NO_INTERFACE = 0,   // no up, running wired interface with an address
    SF_WIRED_PROBE_UNREACHABLE = 1,    // wired present; no bound connect succeeded
    SF_WIRED_PROBE_REACHABLE = 2,      // at least one route returned
    SF_WIRED_PROBE_RESOLVE_FAILED = 3, // wired present; the host did not resolve
    SF_WIRED_PROBE_CANCELLED = 4,
    SF_WIRED_PROBE_INVALID = 5         // bad arguments, or no socket could be created
};
typedef struct {
    char address[SF_WIRED_ADDRESS_SIZE];  // numeric host; scoped IPv6 keeps its %interface
    char interface_name[SF_INTERFACE_NAME_SIZE];
    uint32_t interface_index;
    uint8_t family;                       // 4 or 6
} SFWiredRoute;
typedef struct {
    uint8_t result;            // SF_WIRED_PROBE_*
    uint8_t wired_interfaces;  // wired interfaces found (saturates)
    uint8_t attempts;          // bound connects started
    uint8_t routes;            // entries written to routes_found
    SFWiredRoute routes_found[SF_WIRED_ROUTE_MAX];
} SFWiredProbe;
typedef struct SFProbeCancel SFProbeCancel;
SFProbeCancel *sf_probe_cancel_create(void);
void sf_probe_cancel_signal(SFProbeCancel *cancel);
void sf_probe_cancel_destroy(SFProbeCancel *cancel);
void sf_wired_route_probe(const char *host, uint16_t port, int timeout_ms, SFProbeCancel *cancel, SFWiredProbe *result);
const char *sf_stream_launch_query(void);
// Both RTSP and HTTPS launch/resume use this single channel-mask mapping.
// Unsupported channel counts return zero.
int sf_stream_audio_configuration(int channels);
uint32_t sf_stream_surround_audio_info(int channels);
// Server-free seam runs the exact frame flattener, callback, and exactly-once completion owner.
// A valid acquired frame is completed once even if malformed, cancelled, or rejected.
bool sf_stream_validate_keyboard_wire_codes(void);
bool sf_stream_validate_keyboard_text_and_chords(void);
bool sf_stream_validate_native_touch(void);
bool sf_stream_validate_video_telemetry(void);
bool sf_stream_validate_cancel_state_race(void);
bool sf_stream_validate_clock_mapping(void);
bool sf_stream_validate_event_retirement(void);
bool sf_stream_validate_controller_extensions(void);
bool sf_stream_validate_pyrowave_sideband(void);
bool sf_stream_validate_pyrowave_queue_ownership(void);
int sf_stream_validate_frame_ownership(unsigned scenario, unsigned *completions, unsigned *submissions);
#ifdef __cplusplus
}
#endif
