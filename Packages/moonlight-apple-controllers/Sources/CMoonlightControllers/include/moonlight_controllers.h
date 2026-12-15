/*
 * MoonlightControllersC: an optional, thin C interface over the MoonlightAppleControllers Swift
 * engine. The Swift engine and MoonlightControllerCore remain the only implementation: every
 * function here forwards to them. GPL-3.0-or-later, like the package.
 *
 * ABI: MCL_ABI_VERSION, strict equality. Every caller-supplied struct begins with struct_size and
 * version; a mismatch returns MCL_VERSION_MISMATCH and changes nothing.
 *
 * Threads. Ordinary calls (managers, sessions, notifications, BLE control, utility owners and
 * parsers, platform queries) must be made on the process's physical main thread, and that thread
 * must keep running the main run loop (NSApplicationMain/UIApplicationMain, CFRunLoopRun, or an
 * equivalent loop that services the main dispatch queue on that thread). dispatch_main() is not
 * supported. A call from another thread returns MCL_WRONG_THREAD before touching any state.
 * Two ingress functions are the exceptions and may be called from any thread:
 * mcl_source_publish and mcl_source_stop_complete.
 *
 * Handles are generation tokens, never pointers, and ids are never reused within a process. A
 * released or revoked handle returns MCL_INVALID_HANDLE and never writes outputs. Outputs are
 * written only when a call returns MCL_OK.
 *
 * Contexts. Each context a client supplies through a successful call is released exactly once, on
 * a fresh main-queue turn, after every callback frame that uses it has returned: by its struct's
 * dispose (or, for a sink, its retire). Where that callback is optional and NULL, the field's
 * comment names the point after which the context is no longer used.
 *
 * Callback frames. Reentrancy and disposal are tracked per process, not per object: a
 * presentation policy rejects every ordinary call (MCL_REENTRANT_CALL), and manager destroy is
 * BUSY inside any client frame of that manager (sink, event, local input, factory, retire, fire).
 * Custom-source vtable calls and the presentation policy are not counted as frames of a session
 * for its retirement: a session whose source can still be called has not stopped that source and
 * so is not quiescent, and a presentation policy runs only inside an engine call on an active
 * session; retirement therefore cannot coincide with either.
 *
 * Privacy: identifiers, serials, attribute values, candidate UUIDs and report bytes passed
 * through this interface are local data. Never log or export them as diagnostics.
 */
#ifndef MOONLIGHT_CONTROLLERS_H
#define MOONLIGHT_CONTROLLERS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MCL_ABI_VERSION 1u

/* ---- Status domain: what the call itself did. ---- */
typedef int32_t mcl_status;
#define MCL_OK 0
#define MCL_WRONG_THREAD 1
#define MCL_INVALID_HANDLE 2
#define MCL_INVALID_ARGUMENT 3
#define MCL_BUSY 4
#define MCL_ENDED 5
#define MCL_REENTRANT_CALL 6
#define MCL_ALREADY_FIRED 7
#define MCL_UNSUPPORTED_PLATFORM 8
#define MCL_VERSION_MISMATCH 9

/* ---- Handles (generation tokens; 0 is never valid). ---- */
typedef struct { uint64_t id; } mcl_manager_ref;
typedef struct { uint64_t id; } mcl_session_ref;
typedef struct { uint64_t id; } mcl_notification_ref;
typedef struct { uint64_t id; } mcl_source_ref;
typedef struct { uint64_t id; } mcl_ble_central_ref;
typedef struct { uint64_t id; } mcl_ble_flow_ref;
typedef struct { uint64_t id; } mcl_ble_link_ref;
/* An attachment is meaningful only within its session; ids are never reused. */
typedef struct { uint64_t id; } mcl_attachment;
/* Ingress endpoints of one custom source (any-thread functions). */
typedef struct { uint64_t id; } mcl_source_publisher;
typedef struct { uint64_t id; } mcl_stop_token;

/* ---- Values (fixed-width mirrors of MoonlightControllerCore values). ---- */
typedef struct {
    uint32_t buttons;            /* ControllerButtons raw value */
    uint8_t left_trigger, right_trigger;
    int16_t left_x, left_y, right_x, right_y;
} mcl_input_state;

#define MCL_TOUCH_BEGAN 1
#define MCL_TOUCH_ENDED 2
#define MCL_TOUCH_MOVED 3
typedef struct { uint8_t phase, surface; uint32_t finger; float x, y, pressure; } mcl_touch;

#define MCL_SENSOR_ACCELEROMETER 1
#define MCL_SENSOR_GYROSCOPE 2
typedef struct { uint8_t sensor; float x, y, z; } mcl_motion_sample;

/* GameStream battery states (LI_BATTERY_STATE_*), as ControllerBatteryState. */
#define MCL_BATTERY_UNKNOWN 0
#define MCL_BATTERY_NOT_PRESENT 1
#define MCL_BATTERY_DISCHARGING 2
#define MCL_BATTERY_CHARGING 3
#define MCL_BATTERY_NOT_CHARGING 4
#define MCL_BATTERY_FULL 5
#define MCL_BATTERY_PERCENT_UNKNOWN 0xFF

#define MCL_TRANSPORT_USB 0
#define MCL_TRANSPORT_BLUETOOTH 1
#define MCL_TRANSPORT_PUCK 2

#define MCL_ROUTE_GAME_CONTROLLER 0
#define MCL_ROUTE_NATIVE_STEAM 1

#define MCL_KIND_STEAM_CONTROLLER 0
#define MCL_KIND_XBOX 1
#define MCL_KIND_DUALSENSE 2
#define MCL_KIND_DUALSHOCK4 3
#define MCL_KIND_NINTENDO 4
#define MCL_KIND_OTHER 5

typedef struct {
    uint8_t route;               /* MCL_ROUTE_* */
    uint8_t transport;           /* MCL_TRANSPORT_* when route is native */
    uint8_t kind;                /* MCL_KIND_* */
    uint16_t features;           /* ControllerDevice.Features raw value */
    uint32_t buttons;
} mcl_device;

#define MCL_PRESENT_TOUCH_NONE 0
#define MCL_PRESENT_TOUCH_SEPARATE 1
#define MCL_PRESENT_TOUCH_COMBINED 2
typedef struct { uint32_t buttons; uint8_t touch, motion, battery, steam_attributes; } mcl_presentation;

/* Present bits for mcl_steam_attributes.present. */
#define MCL_ATTR_FIRMWARE_BUILD_TIME (1u << 0)
#define MCL_ATTR_BOOTLOADER_BUILD_TIME (1u << 1)
#define MCL_ATTR_BOARD_REVISION (1u << 2)
#define MCL_ATTR_CAPABILITIES (1u << 3)
#define MCL_ATTR_RADIO_FIRMWARE_BUILD_TIME (1u << 4)
#define MCL_ATTR_DONGLE_FIRMWARE_BUILD_TIME (1u << 5)
#define MCL_ATTR_BUILD_ID (1u << 6)
#define MCL_ATTR_UNIT_SERIAL (1u << 7)
#define MCL_ATTR_BOARD_SERIAL (1u << 8)
/* Never log these values. Strings are NUL-terminated ASCII. */
typedef struct {
    uint8_t transport;
    uint32_t present;
    uint32_t firmware_build_time, bootloader_build_time, board_revision, capabilities;
    uint32_t radio_firmware_build_time, dongle_firmware_build_time;
    char build_id[16], unit_serial[16], board_serial[16];
} mcl_steam_attributes;

/* A parsed Steam Controller input report. Pad presence is has_left_pad/has_right_pad. */
typedef struct { float x, y, pressure; } mcl_pad_contact;
typedef struct {
    mcl_input_state state;
    uint8_t has_left_pad, has_right_pad;
    mcl_pad_contact left_pad, right_pad;
} mcl_steam_report;

/* Adaptive trigger effect (MoonlightControllerCore.AdaptiveTriggerEffect). */
#define MCL_TRIGGER_UNCHANGED 0
#define MCL_TRIGGER_OFF 1
#define MCL_TRIGGER_FEEDBACK 2
#define MCL_TRIGGER_WEAPON 3
#define MCL_TRIGGER_VIBRATION 4
#define MCL_TRIGGER_ZONES 10
typedef struct {
    uint32_t kind;               /* MCL_TRIGGER_* */
    float zones[MCL_TRIGGER_ZONES]; /* feedback strengths or vibration amplitudes */
    float start, end, strength;  /* weapon */
    float frequency;             /* vibration */
} mcl_trigger_effect;

/* ---- Sink: the client's transport for one session (main thread, synchronous). ---- */
#define MCL_DELIVERY_ACCEPTED 0
#define MCL_DELIVERY_BLOCKED 1
#define MCL_DELIVERY_UNSUPPORTED 2
#define MCL_DELIVERY_FAILED 3
/*
 * Sink calls are serialized: never nested within one another or within any other client
 * callback. Final releases of an ended session still reach this sink. Borrowed pointers are valid
 * only during the call. `retire(context)` runs exactly once, on a fresh main-queue turn, after the
 * session has ended, is quiescent and no call or callback frame for it remains; the context may be
 * freed there.
 */
typedef struct {
    uint32_t struct_size, version;
    void *context;
    int32_t (*arrival)(void *context, uint8_t slot, uint16_t slots, const mcl_device *device,
                       const mcl_presentation *presentation);
    int32_t (*state)(void *context, uint8_t slot, uint16_t slots, const mcl_input_state *state);
    int32_t (*touch)(void *context, uint8_t slot, const mcl_touch *touch);
    int32_t (*motion)(void *context, uint8_t slot, const mcl_motion_sample *sample);
    int32_t (*battery)(void *context, uint8_t slot, uint8_t state, uint8_t percent);
    int32_t (*steam_attributes)(void *context, uint8_t slot, const mcl_steam_attributes *attributes);
    int32_t (*release_held_input)(void *context);
    void (*input_cleanup_failed)(void *context);
    void (*retire)(void *context);
} mcl_sink;

/* ---- Manager events (main thread, within a callout; may nest in a sink call). ---- */
#define MCL_EVENT_ATTACHED 1
#define MCL_EVENT_REMOVED 2
#define MCL_EVENT_NATIVE_ACCESS_DENIED 3
#define MCL_EVENT_NATIVE_ACCESS_RESTORED 4
#define MCL_EVENT_HAPTICS_FAILED 5
#define MCL_EVENT_HAPTICS_ROUTE 6
#define MCL_HAPTIC_PATTERN_PLAYER 1
#define MCL_HAPTIC_EVENT_PLAYER 2
#define MCL_HAPTIC_PATTERN_DATA 3
typedef struct {
    uint32_t kind;               /* MCL_EVENT_* */
    uint8_t slot;
    mcl_attachment attachment;   /* attached, removed */
    mcl_device device;           /* attached */
    uint8_t input_monitoring_granted; /* native access denied */
    int32_t haptic_route;        /* haptics failed/route: MCL_HAPTIC_* */
    int64_t code;                /* haptics failed */
} mcl_event;

#define MCL_LOCAL_ATTACHED 1
#define MCL_LOCAL_CHANGED 2
#define MCL_LOCAL_REMOVED 3

#define MCL_MANAGER_NO_GAME_CONTROLLER (1u << 0) /* observe no GameController devices (native-only/headless clients) */
typedef struct {
    uint32_t struct_size, version;
    void *context;
    void (*on_event)(void *context, const mcl_event *event);                 /* optional */
    void (*local_input)(void *context, int32_t slot, uint32_t kind, const mcl_input_state *state); /* optional */
    void (*dispose)(void *context);  /* once, fresh main turn, after a successful mcl_manager_destroy */
    uint32_t flags;                  /* MCL_MANAGER_* */
    uint32_t retry_delay_count;      /* 0: the engine's default bounded retry */
    const double *retry_delays;      /* seconds; copied */
} mcl_manager_options;

/* ---- Native sources. ---- */
#define MCL_NATIVE_NONE 0
#define MCL_NATIVE_CUSTOM 1          /* the session's native_source factory supplies an mcl_source_ref */
#define MCL_NATIVE_MAC_STEAM_HID 2   /* the package's macOS IOHID reader (macOS only) */
#define MCL_NATIVE_IOS_STEAM_BLE 3   /* the package's iOS Bluetooth LE central (iOS only) */

#define MCL_NATIVE_CONNECTED 1
#define MCL_NATIVE_INPUT 2
#define MCL_NATIVE_BASELINE 3
#define MCL_NATIVE_MOTION 4
#define MCL_NATIVE_BATTERY 5
#define MCL_NATIVE_ATTRIBUTES 6
#define MCL_NATIVE_REMOVED 7
#define MCL_NATIVE_ACCESS_DENIED 8
#define MCL_NATIVE_ACCESS_RESTORED 9
/* One event a custom source publishes. Every pointer is borrowed and copied before return. */
typedef struct {
    uint32_t struct_size, version;
    uint32_t kind;               /* MCL_NATIVE_* */
    uint64_t connection;
    uint8_t transport;           /* connected */
    uint8_t reports_battery;     /* connected */
    const uint8_t *report;       /* input, baseline: a complete 0x42/0x45/0x47 report with its id */
    size_t report_count;
    uint64_t epoch;              /* baseline */
    const mcl_motion_sample *samples; size_t sample_count; /* motion */
    uint8_t battery_state, battery_percent;                /* battery */
    const mcl_steam_attributes *attributes;                /* attributes */
    uint8_t input_monitoring_granted;                      /* access denied */
} mcl_native_event;

/*
 * Production custom source, mirroring NativeSteamControllerSource: one-shot, owning its own
 * queue. Functions are called on the main thread; implementations hop to their own queue.
 * `stop` must call mcl_source_stop_complete(token) exactly once, from any thread, after its last
 * published event; it must never wait on the main thread. A second stop adds to the same cleanup
 * (same token). `dispose(context)` runs once on a fresh main turn after stop completion, the
 * engine's release of the source, and every vtable frame have returned.
 */
typedef struct {
    uint32_t struct_size, version;
    void *context;
    void (*start)(void *context, mcl_source_publisher publisher);
    void (*stop)(void *context, mcl_stop_token token);
    void (*rumble)(void *context, uint64_t connection, uint16_t low, uint16_t high);
    void (*haptic)(void *context, uint64_t connection, const uint8_t *report, size_t count);
    void (*host_settings)(void *context, uint64_t connection, uint8_t command, const uint8_t *triples, size_t count);
    void (*set_motion_rate)(void *context, uint64_t connection, uint8_t sensor, uint16_t hz);
    void (*resume_input)(void *context, uint64_t epoch); /* publish a baseline with this epoch per link */
    void (*dispose)(void *context);
} mcl_source_vtable;

/* ---- Session options. ----
 * `context` is passed to presentation and native_source. Neither is called after the session's
 * sink `retire` has begun. When `dispose` is set it runs exactly once, on a fresh main-queue turn
 * after that retire has returned, and the context may be freed there. With `dispose` NULL the
 * client frees the context itself, at the earliest inside the sink's `retire`. Options passed to a
 * call that does not return MCL_OK are never used again and their dispose is never called. */
typedef struct {
    uint32_t struct_size, version;
    void *context;               /* for presentation, native_source and dispose */
    /* Called directly (not as a callout): must be pure and quick. Every mcl_* call made inside it
       returns MCL_REENTRANT_CALL. NULL presents everything the device offers. */
    void (*presentation)(void *context, const mcl_device *device, mcl_presentation *out);
    uint32_t native_kind;        /* MCL_NATIVE_* */
    /* MCL_NATIVE_CUSTOM: called once at transport readiness; return 1 and an unbound source
       created with mcl_source_create to hand it to the session, or 0 for none. */
    int32_t (*native_source)(void *context, mcl_source_ref *out);
    mcl_ble_central_ref ble_central; /* MCL_NATIVE_IOS_STEAM_BLE */
    void (*dispose)(void *context);  /* optional; once, fresh main turn, after the sink's retire */
} mcl_session_options;

/* ---- Feedback. Status says what the call did; the outcome says what became of the request. ---- */
#define MCL_FEEDBACK_RUMBLE 1
#define MCL_FEEDBACK_TRIGGER_RUMBLE 2
#define MCL_FEEDBACK_STEAM_HAPTIC 3
#define MCL_FEEDBACK_STEAM_SETTINGS 4
#define MCL_FEEDBACK_MOTION_RATE 5
#define MCL_FEEDBACK_LIGHT 6
#define MCL_FEEDBACK_ADAPTIVE_TRIGGERS 7
typedef struct {
    uint32_t struct_size, version;
    uint32_t kind;                     /* MCL_FEEDBACK_* */
    uint16_t low, high;                /* rumble, trigger rumble (left=low, right=high) */
    const uint8_t *bytes; size_t count;/* steam haptic report; settings triples (borrowed) */
    uint8_t command;                   /* steam settings */
    uint8_t sensor; uint16_t hz;       /* motion rate */
    uint8_t red, green, blue;          /* light */
    mcl_trigger_effect left_trigger, right_trigger; /* adaptive triggers (MCL_TRIGGER_UNCHANGED = nil) */
} mcl_feedback;

#define MCL_FEEDBACK_ACCEPTED 0
#define MCL_FEEDBACK_PAUSED 1
#define MCL_FEEDBACK_UNSUPPORTED 2
#define MCL_FEEDBACK_INVALID 3
#define MCL_FEEDBACK_DETACHED 4
#define MCL_FEEDBACK_ENDED 5
#define MCL_FEEDBACK_ROUTE_NONE 0
#define MCL_FEEDBACK_ROUTE_NATIVE_STEAM 1
#define MCL_FEEDBACK_ROUTE_GAME_CONTROLLER 2
typedef struct { int32_t result; uint32_t route; uint64_t connection; } mcl_feedback_outcome;

/* ---- Notifications. fire runs at most once on a fresh main turn; dispose exactly once. ---- */
typedef struct {
    uint32_t struct_size, version;
    void *context;
    void (*fire)(void *context);
    void (*dispose)(void *context);
} mcl_notification;

/* ---- iOS Bluetooth LE central (stage C3). ---- */
typedef struct { uint8_t bytes[16]; } mcl_uuid;

#define MCL_BLE_AUTH_NOT_DETERMINED 0
#define MCL_BLE_AUTH_ALLOWED 1
#define MCL_BLE_AUTH_DENIED 2
#define MCL_BLE_AUTH_RESTRICTED 3
#define MCL_BLE_POWER_UNKNOWN 0
#define MCL_BLE_POWER_ON 1
#define MCL_BLE_POWER_OFF 2
#define MCL_BLE_POWER_UNSUPPORTED 3

/* Display states S0-S15 (SteamControllerBluetoothDisplay). */
#define MCL_BLE_PERMISSION_NOT_ASKED 0
#define MCL_BLE_NOT_CONNECTED 1
#define MCL_BLE_LOOKING 2
#define MCL_BLE_CHOOSING 3
#define MCL_BLE_CONNECTING 4
#define MCL_BLE_CONNECTED 5
#define MCL_BLE_RECONNECTING 6
#define MCL_BLE_NOT_FOUND 7
#define MCL_BLE_COULD_NOT_CONNECT 8
#define MCL_BLE_DISCONNECTED_BY_USER 9
#define MCL_BLE_BLUETOOTH_OFF 10
#define MCL_BLE_DENIED 11
#define MCL_BLE_RESTRICTED 12
#define MCL_BLE_UNSUPPORTED 13
typedef struct { uint32_t state; int32_t count; uint8_t vibration_stopped; } mcl_ble_display;

/* Flow events (SteamControllerBluetoothFlow.Event). */
#define MCL_BLE_EV_CONNECT_TAPPED 1
#define MCL_BLE_EV_CANCEL_TAPPED 2
#define MCL_BLE_EV_DISCONNECT_TAPPED 3
#define MCL_BLE_EV_CHOSE 4
#define MCL_BLE_EV_MANAGER_STATE 5
#define MCL_BLE_EV_RETRIEVED 6
#define MCL_BLE_EV_DISCOVERED 7
#define MCL_BLE_EV_CHOICE_DUE 8
#define MCL_BLE_EV_SCAN_ENDED 9
#define MCL_BLE_EV_FIRST_INPUT 10
#define MCL_BLE_EV_CONNECT_FAILED 11
#define MCL_BLE_EV_DISCONNECTED 12
#define MCL_BLE_EV_PAIRING_TIMEOUT 13
#define MCL_BLE_EV_RECONNECT_WINDOW_ENDED 14
#define MCL_BLE_EV_OUTPUT_RETIRED 15
#define MCL_BLE_EV_AUTHORIZATION 16
#define MCL_BLE_EV_BECAME_ACTIVE 17
#define MCL_BLE_EV_STREAM_STARTING 18
#define MCL_BLE_EV_ENTERED_BACKGROUND 19
typedef struct {
    uint32_t struct_size, version;
    uint32_t kind;                 /* MCL_BLE_EV_* */
    mcl_uuid peripheral;           /* chose, discovered, first input, connect failed, disconnected, timeouts */
    const mcl_uuid *peripherals; size_t count; /* retrieved (borrowed) */
    uint32_t power;                /* manager state */
    uint32_t authorization;        /* manager state, authorization */
} mcl_ble_flow_event;

/* Flow commands (SteamControllerBluetoothFlow.Command). */
#define MCL_BLE_CMD_CREATE_MANAGER 1
#define MCL_BLE_CMD_RETRIEVE 2
#define MCL_BLE_CMD_SCAN 3
#define MCL_BLE_CMD_STOP_SCAN 4
#define MCL_BLE_CMD_SCHEDULE_CHOICE 5
#define MCL_BLE_CMD_CONNECT 6
#define MCL_BLE_CMD_CANCEL_CONNECTION 7
#define MCL_BLE_CMD_SCHEDULE_PAIRING_TIMEOUT 8
#define MCL_BLE_CMD_SCHEDULE_RECONNECT_WINDOW 9
#define MCL_BLE_CMD_REMEMBER 10
#define MCL_BLE_CMD_SET_USER_DISCONNECTED 11
/* One event yields at most this many commands; a smaller buffer returns MCL_INVALID_ARGUMENT
   and leaves the flow unchanged. */
#define MCL_BLE_FLOW_MAX_COMMANDS 16
typedef struct { uint32_t kind; mcl_uuid peripheral; uint8_t flag; /* retrieve quiet, user disconnected */ } mcl_ble_flow_command;

/*
 * Store and change callbacks for the central. Loads run during mcl_ble_central_create on the
 * calling (main) thread. Saves and on_change run on the central's private serial queue: they
 * must be thread-safe, must not block on main, and may schedule ordinary calls asynchronously to
 * main. Concrete storage and presentation are the client's. `dispose` runs once on a fresh main
 * turn after the central is destroyed, its engine is released and every store/change frame has
 * returned.
 */
typedef struct {
    uint32_t struct_size, version;
    void *context;
    int32_t (*load_remembered)(void *context, mcl_uuid *out); /* 0 = none */
    void (*save_remembered)(void *context, const mcl_uuid *id);
    int32_t (*load_user_disconnected)(void *context);
    void (*save_user_disconnected)(void *context, int32_t value);
    void (*on_change)(void *context, const mcl_ble_display *display, const mcl_uuid *candidates, size_t count);
    void (*dispose)(void *context);
} mcl_ble_client;

/* GATT operations for a Core BLE link owner (utility route). Completions are reported back with
   the mcl_ble_link_* functions on the main thread. `on_event` receives the link's published
   events (borrowed). `dispose` runs once on a fresh main turn after mcl_ble_link_destroy. */
#define MCL_LINK_ACTIVE 0
#define MCL_LINK_RETIRE 1
#define MCL_LINK_STALE 2
typedef struct {
    uint32_t kind;               /* MCL_NATIVE_CONNECTED..ATTRIBUTES */
    uint64_t connection;
    uint8_t transport, reports_battery;
    mcl_steam_report report;     /* input, baseline */
    uint64_t epoch;              /* baseline */
    const mcl_motion_sample *samples; size_t sample_count;
    uint8_t battery_state, battery_percent;
    mcl_steam_attributes attributes;
} mcl_link_event;
typedef struct {
    uint32_t struct_size, version;
    void *context;
    void (*write_feature)(void *context, const uint8_t *bytes, size_t count);
    void (*read_feature)(void *context);
    int32_t (*write_output)(void *context, uint8_t report_id, const uint8_t *bytes, size_t count);
    void (*on_event)(void *context, const mcl_link_event *event);
    void (*dispose)(void *context);
} mcl_ble_gatt;

/* ======================= Functions ======================= */

uint32_t mcl_abi_version(void);                                   /* any thread */

/* Stage C1: manager and session lifecycle. */
mcl_status mcl_manager_create(const mcl_manager_options *options, mcl_manager_ref *out);
mcl_status mcl_manager_destroy(mcl_manager_ref manager);          /* BUSY unless every session record is retired and no frame runs */
mcl_status mcl_manager_generation(mcl_manager_ref manager, uint64_t *out);
mcl_status mcl_manager_paused(mcl_manager_ref manager, int32_t *out);
mcl_status mcl_manager_set_local_input(mcl_manager_ref manager, int32_t enabled, int32_t reset);
mcl_status mcl_manager_delivers_local_input(mcl_manager_ref manager, int32_t *out);

mcl_status mcl_session_begin(mcl_manager_ref manager, const mcl_sink *sink, const mcl_session_options *options,
                             mcl_session_ref *out);
mcl_status mcl_session_transport_ready(mcl_session_ref session);
mcl_status mcl_session_pause(mcl_session_ref session);
mcl_status mcl_session_resume(mcl_session_ref session);
mcl_status mcl_session_end(mcl_session_ref session);
mcl_status mcl_session_release(mcl_session_ref session);          /* the handle dies; never ends the session */
mcl_status mcl_session_is_active(mcl_session_ref session, int32_t *out);
mcl_status mcl_session_is_quiescent(mcl_session_ref session, int32_t *out);
mcl_status mcl_session_owes_neutralization(mcl_session_ref session, int32_t *out);
mcl_status mcl_session_retry_owed_neutralization(mcl_session_ref session, int32_t *still_owed);
mcl_status mcl_session_attachment(mcl_session_ref session, uint8_t slot, mcl_attachment *out, int32_t *present);
mcl_status mcl_session_feedback_slot(mcl_session_ref session, uint8_t slot, const mcl_feedback *feedback,
                                     mcl_feedback_outcome *out);
mcl_status mcl_session_feedback_attachment(mcl_session_ref session, mcl_attachment attachment,
                                           const mcl_feedback *feedback, mcl_feedback_outcome *out);
mcl_status mcl_session_notify_quiescent(mcl_session_ref session, const mcl_notification *notification,
                                        mcl_notification_ref *out);
mcl_status mcl_notification_cancel(mcl_notification_ref notification); /* OK | ALREADY_FIRED | INVALID_HANDLE */

/* Stage C1: macOS input access. The query never prompts; the request shows the system prompt and
   is for the client's own explicit action. Other platforms: MCL_UNSUPPORTED_PLATFORM. */
mcl_status mcl_mac_input_access(int32_t *authorized);
mcl_status mcl_mac_request_input_access(int32_t *granted);

/* Stage C2: production custom sources. */
mcl_status mcl_source_create(const mcl_source_vtable *vtable, mcl_source_ref *out);
mcl_status mcl_source_release(mcl_source_ref source);             /* only a source never handed to a session */
mcl_status mcl_source_publish(mcl_source_publisher publisher, const mcl_native_event *event); /* any thread; ENDED after stop */
mcl_status mcl_source_stop_complete(mcl_stop_token token);        /* any thread; once */

/* Stage C3: iOS Bluetooth LE central. Other platforms: MCL_UNSUPPORTED_PLATFORM. */
mcl_status mcl_ble_central_create(const mcl_ble_client *client, mcl_ble_central_ref *out); /* never prompts */
mcl_status mcl_ble_central_handle(mcl_ble_central_ref central, const mcl_ble_flow_event *event);
mcl_status mcl_ble_authorization(uint32_t *out);                  /* class read; never prompts */
mcl_status mcl_ble_central_destroy(mcl_ble_central_ref central);  /* BUSY while a session's BLE source has not stopped */

/* Core utility routes: parsers and values (main thread; no engine copy). */
mcl_status mcl_parse_steam_report(const uint8_t *bytes, size_t count, mcl_steam_report *out);
mcl_status mcl_parse_steam_battery(const uint8_t *bytes, size_t count, uint8_t *state, uint8_t *percent);
mcl_status mcl_parse_steam_imu(const uint8_t *bytes, size_t count, mcl_motion_sample *accelerometer,
                               mcl_motion_sample *gyroscope);
mcl_status mcl_steam_haptic_report_size(uint8_t report_id, size_t *out);
mcl_status mcl_steam_haptic_report_is_valid(const uint8_t *report, size_t count, int32_t *out);

/* Core utility routes: Bluetooth LE connection flow owner (the Swift state machine). */
mcl_status mcl_ble_flow_create(uint32_t authorization, const mcl_uuid *remembered, int32_t user_disconnected,
                               mcl_ble_flow_ref *out);
mcl_status mcl_ble_flow_handle(mcl_ble_flow_ref flow, const mcl_ble_flow_event *event,
                               mcl_ble_flow_command *commands, size_t capacity, size_t *count);
mcl_status mcl_ble_flow_display(mcl_ble_flow_ref flow, mcl_ble_display *out);
mcl_status mcl_ble_flow_destroy(mcl_ble_flow_ref flow);

/* Core utility routes: Bluetooth LE GATT link owner (the Swift link). `now` is seconds on the
   client's monotonic clock; `status` receives MCL_LINK_*. */
mcl_status mcl_ble_link_create(uint64_t connection, const mcl_ble_gatt *gatt, int32_t offers_motion,
                               int32_t reports_battery, double now, mcl_ble_link_ref *out);
mcl_status mcl_ble_link_notified(mcl_ble_link_ref link, uint8_t report_id, const uint8_t *payload, size_t count, double now);
mcl_status mcl_ble_link_feature_written(mcl_ble_link_ref link, int32_t success, double now, int32_t *status);
mcl_status mcl_ble_link_feature_read(mcl_ble_link_ref link, const uint8_t *bytes, size_t count, int32_t has_bytes,
                                     double now, int32_t *status);
mcl_status mcl_ble_link_output_written(mcl_ble_link_ref link, int32_t success, double now, int32_t *status);
mcl_status mcl_ble_link_tick(mcl_ble_link_ref link, double now, int32_t *status);
mcl_status mcl_ble_link_rumble(mcl_ble_link_ref link, uint16_t low, uint16_t high, double now, int32_t *status);
mcl_status mcl_ble_link_haptic(mcl_ble_link_ref link, const uint8_t *report, size_t count, double now, int32_t *status);
mcl_status mcl_ble_link_host_settings(mcl_ble_link_ref link, uint8_t command, const uint8_t *triples, size_t count,
                                      double now, int32_t *status);
mcl_status mcl_ble_link_set_motion_rate(mcl_ble_link_ref link, uint8_t sensor, uint16_t hz);
mcl_status mcl_ble_link_resume_input(mcl_ble_link_ref link, uint64_t epoch);
mcl_status mcl_ble_link_restore(mcl_ble_link_ref link, int32_t *queued);
mcl_status mcl_ble_link_destroy(mcl_ble_link_ref link);

#ifdef __cplusplus
}
#endif
#endif
