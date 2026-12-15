/*
 * CScenarioClient: an independent C consumer of MoonlightControllersC and the C runner of the
 * shared Swift/C parity corpus (Tests/ParityCorpus). It is plain C11 against the shipped header
 * and the static library, runs its own CFRunLoop on the physical main thread, and drives scripted
 * sources and sinks only: no controller, GameController device, HID, Bluetooth or prompt.
 *
 *   CScenarioClient --check <corpus-dir>      run every *.scenario, compare with *.golden
 *   CScenarioClient --print <file.scenario>   print one scenario's log
 */
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dirent.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "moonlight_controllers.h"

/* ---------- log ---------- */
static char *log_buf;
static size_t log_len, log_cap;
__attribute__((format(printf, 1, 2))) static void logf_(const char *fmt, ...) {
    char line[1024];
    va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    size_t n = strlen(line);
    if (log_len + n + 2 > log_cap) { log_cap = (log_cap + n + 2) * 2; log_buf = realloc(log_buf, log_cap); }
    memcpy(log_buf + log_len, line, n); log_len += n; log_buf[log_len++] = '\n'; log_buf[log_len] = 0;
}
#define LOG(...) logf_(__VA_ARGS__)

static const char *status_name(mcl_status s) {
    switch (s) {
    case MCL_OK: return "OK"; case MCL_WRONG_THREAD: return "WRONG_THREAD"; case MCL_INVALID_HANDLE: return "INVALID_HANDLE";
    case MCL_INVALID_ARGUMENT: return "INVALID_ARGUMENT"; case MCL_BUSY: return "BUSY"; case MCL_ENDED: return "ENDED";
    case MCL_REENTRANT_CALL: return "REENTRANT_CALL"; case MCL_ALREADY_FIRED: return "ALREADY_FIRED";
    case MCL_UNSUPPORTED_PLATFORM: return "UNSUPPORTED_PLATFORM"; case MCL_VERSION_MISMATCH: return "VERSION_MISMATCH";
    default: return "?";
    }
}
static const char *delivery_name(int32_t d) {
    switch (d) { case MCL_DELIVERY_ACCEPTED: return "accepted"; case MCL_DELIVERY_BLOCKED: return "blocked";
    case MCL_DELIVERY_UNSUPPORTED: return "unsupported"; default: return "failed"; }
}
static int32_t delivery_parse(const char *s) {
    if (!strcmp(s, "blocked")) return MCL_DELIVERY_BLOCKED;
    if (!strcmp(s, "unsupported")) return MCL_DELIVERY_UNSUPPORTED;
    if (!strcmp(s, "failed")) return MCL_DELIVERY_FAILED;
    return MCL_DELIVERY_ACCEPTED;
}

/* ---------- run loop ---------- */
static void drain(void) {
    int idle = 0;
    for (int i = 0; i < 2000 && idle < 4; i++) {
        SInt32 r = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
        idle = (r == kCFRunLoopRunTimedOut) ? idle + 1 : 0;
    }
}
static void wait_ms(int ms) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, ms / 1000.0, false); drain(); }

/* ---------- scenario state ---------- */
static int check_turns; /* see the notifications section */
static int gatt_frames, destroy_link_in_gatt, destroy_flow_in_gatt, gatt_disposes; /* see the link section */
#define MAXS 8
typedef struct {
    int used; char label[8];
    mcl_session_ref ref;
    int32_t arrival_queue[8]; int aq_n;
    int32_t state_result;
    int end_on_arrival, end_on_state, present_call;
    int retired, options_disposed, complete_in_stop, stop_completed;
    /* scripted source */
    int has_source; mcl_source_publisher pub; int started;
    mcl_stop_token token; int stop_requested;
    uint8_t cached[8][46]; int has_cached[8];
} Session;
static Session sessions[MAXS];
static mcl_manager_ref manager;
static uint64_t att_ids[32]; static int att_n;
typedef struct { char label[8]; mcl_notification_ref ref; int cancel_other; } Note; /* cancel_other: index + 1 */
static Note notes[8]; static int note_n;

static void reset_state(void) {
    for (int i = 0; i < MAXS; i++) if (sessions[i].used) { /* contexts are owned until retire/dispose */ }
    check_turns = 0; gatt_frames = 0; destroy_link_in_gatt = 0; destroy_flow_in_gatt = 0; gatt_disposes = 0;
    memset(sessions, 0, sizeof sessions); memset(notes, 0, sizeof notes); att_n = 0; note_n = 0; manager.id = 0;
}
static Session *session_named(const char *label) {
    int n = atoi(label + 1);
    if (n <= 0 || n >= MAXS) { fprintf(stderr, "bad session %s\n", label); exit(2); }
    Session *s = &sessions[n];
    if (!s->used) { s->used = 1; snprintf(s->label, sizeof s->label, "%s", label); s->state_result = MCL_DELIVERY_ACCEPTED; }
    return s;
}
static const char *att_label(uint64_t id) {
    static char buf[8][8]; static int rot;
    for (int i = 0; i < att_n; i++) if (att_ids[i] == id) { rot = (rot + 1) % 8; snprintf(buf[rot], 8, "A%d", i + 1); return buf[rot]; }
    att_ids[att_n++] = id; rot = (rot + 1) % 8; snprintf(buf[rot], 8, "A%d", att_n); return buf[rot];
}

/* ---------- reports ---------- */
static void make_report(uint8_t out[46], const char *btn) {
    memset(out, 0, 46); out[0] = 0x45;
    if (!strcmp(btn, "a")) out[2] = 1;
    else if (!strcmp(btn, "ab")) out[2] = 3;
    else if (!strcmp(btn, "lpad")) { /* left pad touched (bit 25): x 0x4000, y 0x2000, pressure 0x4000 */
        out[5] = 0x02; out[19] = 0x40; out[21] = 0x20; out[23] = 0x40;
    }
}
static uint8_t transport_parse(const char *s) {
    if (!strcmp(s, "usb")) return MCL_TRANSPORT_USB;
    if (!strcmp(s, "bluetooth")) return MCL_TRANSPORT_BLUETOOTH;
    return MCL_TRANSPORT_PUCK;
}
static const char *transport_name(uint8_t t) { return t == MCL_TRANSPORT_USB ? "usb" : t == MCL_TRANSPORT_BLUETOOTH ? "bluetooth" : "puck"; }

/* ---------- sink ---------- */
static int32_t sink_arrival(void *ctx, uint8_t slot, uint16_t slots, const mcl_device *d, const mcl_presentation *p) {
    Session *s = ctx; (void)p;
    if (s->end_on_arrival) { s->end_on_arrival = 0; mcl_status st = mcl_session_end(s->ref); if (st) LOG("[c] end %s in arrival -> %s", s->label, status_name(st)); }
    int32_t r = MCL_DELIVERY_ACCEPTED;
    if (s->aq_n > 0) { r = s->arrival_queue[0]; memmove(s->arrival_queue, s->arrival_queue + 1, sizeof(int32_t) * 7); s->aq_n--; }
    LOG("sink %s arrival slot=%u slots=%u route=%s kind=%u -> %s", s->label, slot, slots,
        d->route == MCL_ROUTE_NATIVE_STEAM ? transport_name(d->transport) : "gc", d->kind, delivery_name(r));
    return r;
}
static int32_t sink_state(void *ctx, uint8_t slot, uint16_t slots, const mcl_input_state *st) {
    Session *s = ctx;
    if (s->end_on_state) { s->end_on_state = 0; mcl_status e = mcl_session_end(s->ref); if (e) LOG("[c] end %s in state -> %s", s->label, status_name(e)); }
    LOG("sink %s state slot=%u slots=%u buttons=0x%x -> %s", s->label, slot, slots, st->buttons, delivery_name(s->state_result));
    return s->state_result;
}
static int32_t sink_touch(void *ctx, uint8_t slot, const mcl_touch *t) {
    Session *s = ctx;
    LOG("sink %s touch slot=%u phase=%u surface=%u finger=%u x=%.4f y=%.4f p=%.4f", s->label, slot, t->phase, t->surface,
        t->finger, (double)t->x, (double)t->y, (double)t->pressure);
    return MCL_DELIVERY_ACCEPTED;
}
static int32_t sink_motion(void *ctx, uint8_t slot, const mcl_motion_sample *m) {
    Session *s = ctx;
    LOG("sink %s motion slot=%u sensor=%u x=%.4f y=%.4f z=%.4f", s->label, slot, m->sensor, (double)m->x, (double)m->y, (double)m->z);
    return MCL_DELIVERY_ACCEPTED;
}
static int32_t sink_battery(void *ctx, uint8_t slot, uint8_t state, uint8_t pct) { Session *s = ctx; LOG("sink %s battery slot=%u state=%u pct=%u", s->label, slot, state, pct); return MCL_DELIVERY_ACCEPTED; }
static int32_t sink_attributes(void *ctx, uint8_t slot, const mcl_steam_attributes *a) {
    Session *s = ctx;
    LOG("sink %s attributes slot=%u transport=%u present=0x%x fw=%u build=%.15s", s->label, slot, a->transport, a->present,
        a->firmware_build_time, a->build_id);
    return MCL_DELIVERY_ACCEPTED;
}
static int32_t sink_release(void *ctx) { Session *s = ctx; LOG("sink %s release-held -> accepted", s->label); return MCL_DELIVERY_ACCEPTED; }
static void sink_cleanup_failed(void *ctx) { Session *s = ctx; LOG("sink %s cleanup-failed", s->label); }
static int retire_turn_open;
static void clear_retire_turn(void *unused) { (void)unused; retire_turn_open = 0; }
static void sink_retire(void *ctx) {
    Session *s = ctx;
    if (!retire_turn_open) { retire_turn_open = 1; dispatch_async_f(dispatch_get_main_queue(), NULL, clear_retire_turn); }
    s->retired = 1;
    LOG("[c] sink %s retire", s->label);
}
/* The session options' context (this Session): released after its sink's retire, never twice. */
static void options_dispose(void *ctx) {
    Session *s = ctx;
    LOG("[c] options %s dispose%s%s", s->label, s->retired ? "" : " BEFORE RETIRE",
        s->options_disposed ? " TWICE" : check_turns && retire_turn_open ? " IN THE TURN OF A RETIRE" : "");
    s->options_disposed = 1;
}

/* ---------- scripted source ---------- */
static void publish(Session *s, mcl_native_event *e) {
    e->struct_size = sizeof *e; e->version = MCL_ABI_VERSION;
    mcl_status st = mcl_source_publish(s->pub, e);
    if (st) LOG("[c] publish %s kind=%u -> %s", s->label, e->kind, status_name(st));
}
static void src_start(void *ctx, mcl_source_publisher p) { Session *s = ctx; s->pub = p; s->started = 1; LOG("source %s start", s->label); }
static void src_stop(void *ctx, mcl_stop_token t) {
    Session *s = ctx; s->token = t; s->stop_requested = 1; LOG("source %s stop", s->label);
    if (s->complete_in_stop) {
        s->complete_in_stop = 0;
        LOG("[c] stop-complete %s inside stop -> %s", s->label, status_name(mcl_source_stop_complete(t)));
        s->stop_completed = 1;
    }
}
static void src_rumble(void *ctx, uint64_t c, uint16_t lo, uint16_t hi) { Session *s = ctx; LOG("source %s rumble conn=%llu %u %u", s->label, (unsigned long long)c, lo, hi); }
static void src_haptic(void *ctx, uint64_t c, const uint8_t *r, size_t n) { Session *s = ctx; (void)r; LOG("source %s haptic conn=%llu n=%zu", s->label, (unsigned long long)c, n); }
static void src_settings(void *ctx, uint64_t c, uint8_t cmd, const uint8_t *t, size_t n) { Session *s = ctx; (void)t; LOG("source %s settings conn=%llu cmd=%u n=%zu", s->label, (unsigned long long)c, cmd, n); }
static void src_rate(void *ctx, uint64_t c, uint8_t sensor, uint16_t hz) { Session *s = ctx; LOG("source %s motion-rate conn=%llu sensor=%u hz=%u", s->label, (unsigned long long)c, sensor, hz); }
static void src_resume(void *ctx, uint64_t epoch) {
    Session *s = ctx;
    LOG("source %s resume epoch=%llu", s->label, (unsigned long long)epoch);
    for (int c = 0; c < 8; c++) if (s->has_cached[c]) {
        mcl_native_event e = {0}; e.kind = MCL_NATIVE_BASELINE; e.connection = (uint64_t)c; e.report = s->cached[c]; e.report_count = 46; e.epoch = epoch;
        publish(s, &e);
    }
}
static void src_dispose(void *ctx) { Session *s = ctx; LOG("[c] source %s dispose%s", s->label, s->stop_completed || !s->stop_requested ? "" : " BEFORE STOP COMPLETION"); }

static int32_t factory(void *ctx, mcl_source_ref *out) {
    Session *s = ctx;
    LOG("factory %s", s->label);
    mcl_source_vtable vt = { sizeof vt, MCL_ABI_VERSION, s, src_start, src_stop, src_rumble, src_haptic, src_settings, src_rate, src_resume, src_dispose };
    mcl_status st = mcl_source_create(&vt, out);
    if (st) { LOG("[c] source create -> %s", status_name(st)); return 0; }
    s->has_source = 1;
    return 1;
}

static void presentation(void *ctx, const mcl_device *d, mcl_presentation *out) {
    Session *s = ctx; (void)d; (void)out;
    if (s->present_call) {
        LOG("[c] presentation %s pause -> %s", s->label, status_name(mcl_session_pause(s->ref)));
        LOG("[c] presentation destroy -> %s", status_name(mcl_manager_destroy(manager)));
        /* A valid report and real output storage: only the reentrancy rule can refuse it, and the
           output must keep the caller's bytes. */
        uint8_t report[46]; make_report(report, "a");
        mcl_steam_report out, before; memset(&out, 0xA5, sizeof out); memcpy(&before, &out, sizeof out);
        mcl_status st = mcl_parse_steam_report(report, sizeof report, &out);
        LOG("[c] presentation parse -> %s untouched=%d", status_name(st), memcmp(&out, &before, sizeof out) == 0);
    }
}

/* ---------- manager callbacks ---------- */
static void on_event(void *ctx, const mcl_event *e) {
    (void)ctx;
    switch (e->kind) {
    case MCL_EVENT_ATTACHED: LOG("event attached slot=%u %s", e->slot, att_label(e->attachment.id)); break;
    case MCL_EVENT_REMOVED: LOG("event removed slot=%u %s", e->slot, att_label(e->attachment.id)); break;
    default: LOG("event kind=%u", e->kind);
    }
}
static void manager_dispose(void *ctx) { (void)ctx; LOG("[c] manager dispose"); }

/* ---------- notifications ---------- */
/* Turn check (`check-turns`): a fire or retire marks its main-queue turn; a block queued behind it
   clears the mark. A dispose that still sees the mark ran before that block: in the same turn, or
   in a turn that was already queued when the mark was set. The check is therefore exact only in
   scenarios arranged so that no facade turn is queued ahead of the fire or retire (see r21), and is
   off elsewhere. */
static int fire_turn_open;
static void clear_fire_turn(void *unused) { (void)unused; fire_turn_open = 0; }
static void note_fire(void *ctx) {
    Note *n = ctx;
    if (!fire_turn_open) { fire_turn_open = 1; dispatch_async_f(dispatch_get_main_queue(), NULL, clear_fire_turn); }
    LOG("[c] notification %s fire", n->label);
    /* The only window in which a fired notification still exists: cancelling it is too late. */
    LOG("[c] cancel %s inside fire -> %s", n->label, status_name(mcl_notification_cancel(n->ref)));
    if (n->cancel_other) {
        Note *o = &notes[n->cancel_other - 1];
        LOG("[c] cancel %s inside %s fire -> %s", o->label, n->label, status_name(mcl_notification_cancel(o->ref)));
    }
}
static void note_dispose(void *ctx) {
    Note *n = ctx;
    if (check_turns && fire_turn_open) LOG("[c] notification %s dispose IN THE TURN OF A FIRE", n->label);
    else LOG("[c] notification %s dispose", n->label);
}
static Note *note_named(const char *label) {
    for (int i = 0; i < note_n; i++) if (!strcmp(notes[i].label, label)) return &notes[i];
    snprintf(notes[note_n].label, 8, "%s", label); return &notes[note_n++];
}

/* ---------- threads ---------- */
typedef struct { Session *s; int kind; uint8_t report[46]; uint64_t conn; mcl_status result; int untouched; } ThreadJob;
static void *thread_main(void *arg) {
    ThreadJob *j = arg;
    if (j->kind == 0) {
        mcl_native_event e = {0}; e.struct_size = sizeof e; e.version = MCL_ABI_VERSION;
        e.kind = MCL_NATIVE_INPUT; e.connection = j->conn; e.report = j->report; e.report_count = 46;
        j->result = mcl_source_publish(j->s->pub, &e);
    } else if (j->kind == 1) {
        j->result = mcl_source_stop_complete(j->s->token);
    } else {
        mcl_status a = mcl_session_pause(j->s->ref);
        mcl_feedback f = {0}; f.struct_size = sizeof f; f.version = MCL_ABI_VERSION; f.kind = MCL_FEEDBACK_RUMBLE; f.low = 1; f.high = 1;
        mcl_feedback_outcome o = { -7, 99, 99 };
        mcl_status b = mcl_session_feedback_slot(j->s->ref, 0, &f, &o);
        j->result = (a == b) ? a : -1;
        j->untouched = o.result == -7 && o.route == 99;
    }
    return NULL;
}
static ThreadJob run_thread(ThreadJob job) {
    pthread_t t; pthread_create(&t, NULL, thread_main, &job); pthread_join(t, NULL); return job;
}

/* ---------- flow labels ---------- */
static mcl_ble_flow_ref flow;
static mcl_uuid uuid_label(const char *l) { mcl_uuid u; memset(&u, 0, sizeof u); u.bytes[15] = (uint8_t)atoi(l + 1); return u; }
static uint32_t auth_parse(const char *s) {
    if (!strcmp(s, "allowed")) return MCL_BLE_AUTH_ALLOWED;
    if (!strcmp(s, "denied")) return MCL_BLE_AUTH_DENIED;
    if (!strcmp(s, "restricted")) return MCL_BLE_AUTH_RESTRICTED;
    return MCL_BLE_AUTH_NOT_DETERMINED;
}
static const char *display_name(const mcl_ble_display *d, char *buf) {
    static const char *names[] = { "permissionNotAsked", "notConnected", "looking", "choosing", "connecting", "connected",
        "reconnecting", "notFound", "couldNotConnect", "disconnectedByUser", "bluetoothOff", "denied", "restricted", "unsupported" };
    const char *n = d->state < 14 ? names[d->state] : "?";
    if (d->state == MCL_BLE_CHOOSING) snprintf(buf, 64, "%s(%d)", n, d->count);
    else if (d->state == MCL_BLE_CONNECTED) snprintf(buf, 64, "%s(stopped=%u)", n, d->vibration_stopped);
    else snprintf(buf, 64, "%s", n);
    return buf;
}
static void command_name(const mcl_ble_flow_command *c, char *buf) {
    static const char *names[] = { "?", "createManager", "retrieve", "scan", "stopScan", "scheduleChoice", "connect", "cancelConnection",
        "schedulePairingTimeout", "scheduleReconnectWindow", "remember", "setUserDisconnected" };
    const char *n = c->kind < 12 ? names[c->kind] : "?";
    switch (c->kind) {
    case MCL_BLE_CMD_RETRIEVE: case MCL_BLE_CMD_SET_USER_DISCONNECTED: snprintf(buf, 64, "%s(%u)", n, c->flag); break;
    case MCL_BLE_CMD_CONNECT: case MCL_BLE_CMD_CANCEL_CONNECTION: case MCL_BLE_CMD_SCHEDULE_PAIRING_TIMEOUT:
    case MCL_BLE_CMD_SCHEDULE_RECONNECT_WINDOW: case MCL_BLE_CMD_REMEMBER: snprintf(buf, 64, "%s(U%u)", n, c->peripheral.bytes[15]); break;
    default: snprintf(buf, 64, "%s", n);
    }
}
static void flow_event(char **tok, int n) {
    mcl_ble_flow_event e; memset(&e, 0, sizeof e); e.struct_size = sizeof e; e.version = MCL_ABI_VERSION;
    const char *k = tok[2]; mcl_uuid list[8]; int ln = 0;
    if (!strcmp(k, "connectTapped")) e.kind = MCL_BLE_EV_CONNECT_TAPPED;
    else if (!strcmp(k, "cancelTapped")) e.kind = MCL_BLE_EV_CANCEL_TAPPED;
    else if (!strcmp(k, "disconnectTapped")) e.kind = MCL_BLE_EV_DISCONNECT_TAPPED;
    else if (!strcmp(k, "chose")) { e.kind = MCL_BLE_EV_CHOSE; e.peripheral = uuid_label(tok[3]); }
    else if (!strcmp(k, "managerState")) {
        e.kind = MCL_BLE_EV_MANAGER_STATE;
        e.power = !strcmp(tok[3], "on") ? MCL_BLE_POWER_ON : !strcmp(tok[3], "off") ? MCL_BLE_POWER_OFF :
                  !strcmp(tok[3], "unsupported") ? MCL_BLE_POWER_UNSUPPORTED : MCL_BLE_POWER_UNKNOWN;
        e.authorization = auth_parse(tok[4]);
    }
    else if (!strcmp(k, "retrieved")) { e.kind = MCL_BLE_EV_RETRIEVED; for (int i = 3; i < n; i++) list[ln++] = uuid_label(tok[i]); e.peripherals = ln ? list : NULL; e.count = (size_t)ln; }
    else if (!strcmp(k, "discovered")) { e.kind = MCL_BLE_EV_DISCOVERED; e.peripheral = uuid_label(tok[3]); }
    else if (!strcmp(k, "choiceDue")) e.kind = MCL_BLE_EV_CHOICE_DUE;
    else if (!strcmp(k, "scanEnded")) e.kind = MCL_BLE_EV_SCAN_ENDED;
    else if (!strcmp(k, "firstInput")) { e.kind = MCL_BLE_EV_FIRST_INPUT; e.peripheral = uuid_label(tok[3]); }
    else if (!strcmp(k, "connectFailed")) { e.kind = MCL_BLE_EV_CONNECT_FAILED; e.peripheral = uuid_label(tok[3]); }
    else if (!strcmp(k, "disconnected")) { e.kind = MCL_BLE_EV_DISCONNECTED; e.peripheral = uuid_label(tok[3]); }
    else if (!strcmp(k, "pairingTimeout")) { e.kind = MCL_BLE_EV_PAIRING_TIMEOUT; e.peripheral = uuid_label(tok[3]); }
    else if (!strcmp(k, "reconnectWindowEnded")) { e.kind = MCL_BLE_EV_RECONNECT_WINDOW_ENDED; e.peripheral = uuid_label(tok[3]); }
    else if (!strcmp(k, "outputRetired")) e.kind = MCL_BLE_EV_OUTPUT_RETIRED;
    else if (!strcmp(k, "authorization")) { e.kind = MCL_BLE_EV_AUTHORIZATION; e.authorization = auth_parse(tok[3]); }
    else if (!strcmp(k, "becameActive")) e.kind = MCL_BLE_EV_BECAME_ACTIVE;
    else if (!strcmp(k, "streamStarting")) e.kind = MCL_BLE_EV_STREAM_STARTING;
    else if (!strcmp(k, "enteredBackground")) e.kind = MCL_BLE_EV_ENTERED_BACKGROUND;
    mcl_ble_flow_command cmds[MCL_BLE_FLOW_MAX_COMMANDS]; size_t count = 0;
    mcl_status st = mcl_ble_flow_handle(flow, &e, cmds, MCL_BLE_FLOW_MAX_COMMANDS, &count);
    if (st) { LOG("[c] flow ev %s -> %s", k, status_name(st)); return; }
    char line[512] = "", c[64], d[64];
    for (size_t i = 0; i < count; i++) { command_name(&cmds[i], c); strlcat(line, i ? " " : "", sizeof line); strlcat(line, c, sizeof line); }
    mcl_ble_display disp; mcl_ble_flow_display(flow, &disp);
    LOG("flow ev %s -> [%s] display=%s", k, line, display_name(&disp, d));
}

/* ---------- link ---------- */
static mcl_ble_link_ref link_ref;
static void gatt_frame_hooks(const char *where) {
    if (destroy_link_in_gatt) { destroy_link_in_gatt = 0; LOG("[c] link destroy inside %s -> %s", where, status_name(mcl_ble_link_destroy(link_ref))); }
    if (destroy_flow_in_gatt) { destroy_flow_in_gatt = 0; LOG("[c] flow destroy inside %s -> %s", where, status_name(mcl_ble_flow_destroy(flow))); }
}
static void hex(const uint8_t *b, size_t n, char *out, size_t cap) { out[0] = 0; for (size_t i = 0; i < n && 2 * i + 3 <= cap; i++) snprintf(out + 2 * i, 3, "%02x", b[i]); }
static void gatt_write_feature(void *ctx, const uint8_t *b, size_t n) {
    (void)ctx; gatt_frames++;
    char h[256]; hex(b, n < 100 ? n : 100, h, sizeof h); LOG("gatt feature n=%zu %s", n, h);
    gatt_frame_hooks("feature write"); gatt_frames--;
}
static void gatt_read(void *ctx) { (void)ctx; gatt_frames++; LOG("gatt read"); gatt_frame_hooks("feature read"); gatt_frames--; }
static int32_t gatt_output(void *ctx, uint8_t id, const uint8_t *b, size_t n) {
    (void)ctx; (void)b; gatt_frames++;
    LOG("gatt output id=0x%02x n=%zu", id, n);
    gatt_frame_hooks("output write"); gatt_frames--;
    return id >= 0x80 && id <= 0x85;
}
static void gatt_event(void *ctx, const mcl_link_event *e) {
    (void)ctx;
    if (e->kind == MCL_NATIVE_MOTION) {
        for (size_t i = 0; i < e->sample_count; i++)
            LOG("link-event motion %llu sensor=%u x=%.4f y=%.4f z=%.4f", (unsigned long long)e->connection, e->samples[i].sensor,
                (double)e->samples[i].x, (double)e->samples[i].y, (double)e->samples[i].z);
        return;
    }
    switch (e->kind) {
    case MCL_NATIVE_CONNECTED: LOG("link-event connected %llu transport=%u battery=%u", (unsigned long long)e->connection, e->transport, e->reports_battery); break;
    case MCL_NATIVE_INPUT: LOG("link-event input %llu buttons=0x%x", (unsigned long long)e->connection, e->report.state.buttons); break;
    case MCL_NATIVE_BASELINE: LOG("link-event baseline %llu epoch=%llu", (unsigned long long)e->connection, (unsigned long long)e->epoch); break;
    case MCL_NATIVE_MOTION: LOG("link-event motion %llu n=%zu", (unsigned long long)e->connection, e->sample_count); break;
    case MCL_NATIVE_BATTERY: LOG("link-event battery %llu state=%u pct=%u", (unsigned long long)e->connection, e->battery_state, e->battery_percent); break;
    case MCL_NATIVE_ATTRIBUTES: LOG("link-event attributes %llu present=0x%x fw=%u", (unsigned long long)e->connection, e->attributes.present, e->attributes.firmware_build_time); break;
    }
}
static void gatt_dispose(void *ctx) {
    (void)ctx; gatt_disposes++;
    LOG("[c] gatt dispose%s%s", gatt_frames ? " INSIDE A GATT FRAME" : "", gatt_disposes > 1 ? " TWICE" : "");
}
static const char *link_status(int32_t s) { return s == MCL_LINK_ACTIVE ? "active" : s == MCL_LINK_RETIRE ? "retire" : "stale"; }
static size_t unhex(const char *s, uint8_t *out) { size_t n = strlen(s) / 2; for (size_t i = 0; i < n; i++) sscanf(s + 2 * i, "%2hhx", &out[i]); return n; }

/* ---------- steps ---------- */
static void feedback_step(char **t, int n) {
    Session *s = session_named(t[1]);
    mcl_feedback f; memset(&f, 0, sizeof f); f.struct_size = sizeof f; f.version = MCL_ABI_VERSION;
    int at = 4; const char *kind = t[at]; uint8_t bytes[64];
    if (!strcmp(kind, "rumble")) { f.kind = MCL_FEEDBACK_RUMBLE; f.low = (uint16_t)atoi(t[at + 1]); f.high = (uint16_t)atoi(t[at + 2]); }
    else if (!strcmp(kind, "settings")) { f.kind = MCL_FEEDBACK_STEAM_SETTINGS; f.command = (uint8_t)atoi(t[at + 1]); }
    else if (!strcmp(kind, "haptic")) { f.kind = MCL_FEEDBACK_STEAM_HAPTIC; f.count = unhex(t[at + 1], bytes); f.bytes = bytes; }
    else if (!strcmp(kind, "motion")) { f.kind = MCL_FEEDBACK_MOTION_RATE; f.sensor = (uint8_t)atoi(t[at + 1]); f.hz = (uint16_t)atoi(t[at + 2]); }
    else if (!strcmp(kind, "light")) { f.kind = MCL_FEEDBACK_LIGHT; f.red = (uint8_t)atoi(t[at + 1]); f.green = (uint8_t)atoi(t[at + 2]); f.blue = (uint8_t)atoi(t[at + 3]); }
    (void)n;
    mcl_feedback_outcome o; mcl_status st; char target[16];
    if (!strcmp(t[2], "slot")) { st = mcl_session_feedback_slot(s->ref, (uint8_t)atoi(t[3]), &f, &o); snprintf(target, 16, "slot=%s", t[3]); }
    else {
        int idx = atoi(t[3] + 1) - 1; mcl_attachment a = { idx < att_n ? att_ids[idx] : 0 };
        st = mcl_session_feedback_attachment(s->ref, a, &f, &o); snprintf(target, 16, "att=%s", t[3]);
    }
    if (st) { LOG("[c] feedback %s %s %s -> %s", s->label, target, kind, status_name(st)); return; }
    static const char *res[] = { "accepted", "paused", "unsupported", "invalid", "detached", "ended" };
    if (o.result == MCL_FEEDBACK_ACCEPTED)
        LOG("feedback %s %s %s -> accepted %s %llu", s->label, target, kind, o.route == MCL_FEEDBACK_ROUTE_NATIVE_STEAM ? "native" : "gc", (unsigned long long)o.connection);
    else LOG("feedback %s %s %s -> %s", s->label, target, kind, res[o.result]);
}

static void step(char **t, int n) {
    const char *c = t[0];
    if (!strcmp(c, "manager")) {
        double delays[3] = { 0.01, 0.01, 0.01 };
        mcl_manager_options o; memset(&o, 0, sizeof o);
        o.struct_size = sizeof o; o.version = MCL_ABI_VERSION; o.on_event = on_event; o.dispose = manager_dispose;
        o.flags = MCL_MANAGER_NO_GAME_CONTROLLER;
        if (n > 1 && !strcmp(t[1], "retry")) { o.retry_delay_count = 3; o.retry_delays = delays; }
        mcl_status st = mcl_manager_create(&o, &manager);
        if (st) LOG("[c] manager create -> %s", status_name(st));
    } else if (!strcmp(c, "begin")) {
        Session *s = session_named(t[1]);
        mcl_sink sink = { sizeof sink, MCL_ABI_VERSION, s, sink_arrival, sink_state, sink_touch, sink_motion, sink_battery,
                          sink_attributes, sink_release, sink_cleanup_failed, sink_retire };
        mcl_session_options o; memset(&o, 0, sizeof o); o.struct_size = sizeof o; o.version = MCL_ABI_VERSION; o.context = s;
        o.native_kind = (n > 2 && !strcmp(t[2], "nosource")) ? MCL_NATIVE_NONE : MCL_NATIVE_CUSTOM;
        o.native_source = factory;
        if (s->present_call) o.presentation = presentation;
        o.dispose = options_dispose;
        mcl_status st = mcl_session_begin(manager, &sink, &o, &s->ref);
        if (st) LOG("[c] begin %s -> %s", s->label, status_name(st));
    } else if (!strcmp(c, "ready") || !strcmp(c, "pause") || !strcmp(c, "resume") || !strcmp(c, "end")) {
        Session *s = session_named(t[1]);
        mcl_status st = !strcmp(c, "ready") ? mcl_session_transport_ready(s->ref) : !strcmp(c, "pause") ? mcl_session_pause(s->ref) :
                        !strcmp(c, "resume") ? mcl_session_resume(s->ref) : mcl_session_end(s->ref);
        if (st) LOG("[c] %s %s -> %s", c, s->label, status_name(st));
    } else if (!strcmp(c, "query")) {
        Session *s = session_named(t[1]); int32_t a = -7, q = -7;
        mcl_status st = mcl_session_is_active(s->ref, &a);
        mcl_status st2 = mcl_session_is_quiescent(s->ref, &q);
        if (st || st2) LOG("[c] query %s -> %s untouched=%d", s->label, status_name(st), a == -7 && q == -7);
        else LOG("query %s active=%d quiescent=%d", s->label, a, q);
    } else if (!strcmp(c, "src")) {
        Session *s = session_named(t[1]); const char *k = t[2];
        mcl_native_event e; memset(&e, 0, sizeof e);
        if (!strcmp(k, "connected")) { e.kind = MCL_NATIVE_CONNECTED; e.connection = (uint64_t)atoll(t[3]); e.transport = transport_parse(t[4]); e.reports_battery = 1; publish(s, &e); }
        else if (!strcmp(k, "input")) {
            int conn = atoi(t[3]); make_report(s->cached[conn], t[4]); s->has_cached[conn] = 1;
            /* The report is borrowed: overwrite the caller's copy as soon as the call returns. */
            uint8_t borrowed[46]; memcpy(borrowed, s->cached[conn], 46);
            e.kind = MCL_NATIVE_INPUT; e.connection = (uint64_t)conn; e.report = borrowed; e.report_count = 46; publish(s, &e);
            memset(borrowed, 0xEE, sizeof borrowed);
        }
        else if (!strcmp(k, "motion")) {
            mcl_motion_sample ms[2] = { { MCL_SENSOR_ACCELEROMETER, 1.5f, -2.25f, 9.75f }, { MCL_SENSOR_GYROSCOPE, 0.125f, 0.25f, -0.5f } };
            e.kind = MCL_NATIVE_MOTION; e.connection = (uint64_t)atoll(t[3]); e.samples = ms; e.sample_count = 2; publish(s, &e);
            memset(ms, 0xAB, sizeof ms);
        }
        else if (!strcmp(k, "attributes")) {
            mcl_steam_attributes at; memset(&at, 0, sizeof at); at.transport = MCL_TRANSPORT_PUCK;
            at.present = MCL_ATTR_FIRMWARE_BUILD_TIME | MCL_ATTR_BUILD_ID; at.firmware_build_time = 0x1234; memcpy(at.build_id, "abc", 3);
            e.kind = MCL_NATIVE_ATTRIBUTES; e.connection = (uint64_t)atoll(t[3]); e.attributes = &at; publish(s, &e);
            memset(&at, 0xCD, sizeof at);
        }
        else if (!strcmp(k, "complete-in-stop")) s->complete_in_stop = 1;
        else if (!strcmp(k, "removed")) { int conn = atoi(t[3]); s->has_cached[conn] = 0; e.kind = MCL_NATIVE_REMOVED; e.connection = (uint64_t)conn; publish(s, &e); }
        else if (!strcmp(k, "battery")) { e.kind = MCL_NATIVE_BATTERY; e.connection = (uint64_t)atoll(t[3]); e.battery_state = (uint8_t)atoi(t[4]); e.battery_percent = (uint8_t)atoi(t[5]); publish(s, &e); }
        else if (!strcmp(k, "input-thread")) {
            ThreadJob j = { .s = s, .kind = 0, .conn = (uint64_t)atoll(t[3]) }; make_report(j.report, t[4]);
            j = run_thread(j);
            if (j.result) LOG("[c] publish-thread %s -> %s", s->label, status_name(j.result));
        }
        else if (!strcmp(k, "stop-complete") || !strcmp(k, "stop-complete-thread")) {
            if (!s->stop_requested) { LOG("%s stop-complete: no stop pending", s->label); return; }
            mcl_status st;
            if (!strcmp(k, "stop-complete")) st = mcl_source_stop_complete(s->token);
            else { ThreadJob j = { .s = s, .kind = 1 }; st = run_thread(j).result; }
            if (st) LOG("[c] stop-complete %s -> %s", s->label, status_name(st));
            else { s->stop_completed = 1; LOG("%s stop completed", s->label); }
        }
    } else if (!strcmp(c, "sink")) {
        Session *s = session_named(t[1]);
        if (!strcmp(t[2], "arrival")) { s->aq_n = 0; for (int i = 3; i < n && s->aq_n < 8; i++) s->arrival_queue[s->aq_n++] = delivery_parse(t[i]); }
        else if (!strcmp(t[2], "state")) s->state_result = delivery_parse(t[3]);
        else if (!strcmp(t[2], "on-arrival")) s->end_on_arrival = 1;
        else if (!strcmp(t[2], "on-state")) s->end_on_state = 1;
    } else if (!strcmp(c, "feedback")) {
        feedback_step(t, n);
    } else if (!strcmp(c, "drain")) {
        drain();
    } else if (!strcmp(c, "wait")) {
        wait_ms(atoi(t[1]));
    } else if (!strcmp(c, "release")) {
        Session *s = session_named(t[1]); LOG("[c] release %s -> %s", s->label, status_name(mcl_session_release(s->ref)));
    } else if (!strcmp(c, "destroy")) {
        LOG("[c] destroy -> %s", status_name(mcl_manager_destroy(manager)));
    } else if (!strcmp(c, "notify")) {
        Session *s = session_named(t[1]); Note *note = note_named(t[2]);
        mcl_notification nv = { sizeof nv, MCL_ABI_VERSION, note, note_fire, note_dispose };
        LOG("[c] notify %s %s -> %s", s->label, note->label, status_name(mcl_session_notify_quiescent(s->ref, &nv, &note->ref)));
    } else if (!strcmp(c, "check-turns")) {
        check_turns = 1;
    } else if (!strcmp(c, "cancel-in-fire")) {
        Note *a = note_named(t[1]); Note *b = note_named(t[2]); a->cancel_other = (int)(b - notes) + 1;
    } else if (!strcmp(c, "cancel")) {
        Note *note = note_named(t[1]); LOG("[c] cancel %s -> %s", note->label, status_name(mcl_notification_cancel(note->ref)));
    } else if (!strcmp(c, "present-call")) {
        session_named(t[1])->present_call = 1;
    } else if (!strcmp(c, "thread-call")) {
        Session *s = session_named(t[1]); ThreadJob j = { .s = s, .kind = 2 }; j = run_thread(j);
        LOG("[c] thread-call %s -> %s untouched=%d", s->label, status_name(j.result), j.untouched);
    } else if (!strcmp(c, "stale")) {
        Session *s = session_named(t[1]); mcl_session_ref stale = { s->ref.id + 100000 }; int32_t v = -7;
        LOG("[c] stale pause -> %s", status_name(mcl_session_pause(stale)));
        mcl_status st = mcl_session_is_active(stale, &v);
        LOG("[c] stale is_active -> %s untouched=%d", status_name(st), v == -7);
    } else if (!strcmp(c, "flow")) {
        if (!strcmp(t[1], "new")) { mcl_status st = mcl_ble_flow_create(auth_parse(t[2]), NULL, 0, &flow); if (st) LOG("[c] flow new -> %s", status_name(st));
            mcl_ble_display d; char b[64]; mcl_ble_flow_display(flow, &d); LOG("flow new display=%s", display_name(&d, b)); }
        else if (!strcmp(t[1], "destroy")) LOG("[c] flow destroy -> %s", status_name(mcl_ble_flow_destroy(flow)));
        else if (!strcmp(t[1], "small")) {
            /* A command buffer too small for the event's commands: refused, the flow unchanged. */
            mcl_ble_flow_event e; memset(&e, 0, sizeof e); e.struct_size = sizeof e; e.version = MCL_ABI_VERSION; e.kind = MCL_BLE_EV_CONNECT_TAPPED;
            mcl_ble_display before, after; char b1[64], b2[64]; mcl_ble_flow_display(flow, &before);
            mcl_ble_flow_command one[1]; size_t count = 99;
            mcl_status st = mcl_ble_flow_handle(flow, &e, one, (size_t)atoi(t[2]), &count);
            mcl_ble_flow_display(flow, &after);
            LOG("[c] flow connectTapped capacity=%s -> %s count-untouched=%d display=%s->%s", t[2], status_name(st), count == 99,
                display_name(&before, b1), display_name(&after, b2));
        }
        else flow_event(t, n);
    } else if (!strcmp(c, "report")) {
        uint8_t r[46]; size_t len = 46; make_report(r, t[1]); if (!strcmp(t[1], "short")) len = 10;
        mcl_steam_report out; mcl_status st = mcl_parse_steam_report(r, len, &out);
        if (st) { LOG("report %s -> invalid", t[1]); return; }
        LOG("report %s buttons=0x%x lt=%u rt=%u lx=%d ly=%d rx=%d ry=%d pads=%u/%u", t[1], out.state.buttons, out.state.left_trigger,
            out.state.right_trigger, out.state.left_x, out.state.left_y, out.state.right_x, out.state.right_y, out.has_left_pad, out.has_right_pad);
    } else if (!strcmp(c, "imu")) {
        /* imu 42|45|47|short: accel words 34/36/38 = 1000,-2000,4000; gyro 40/42/44 = 100,-200,300. */
        uint8_t r[54]; memset(r, 0, sizeof r); size_t len = 46;
        r[0] = !strcmp(t[1], "42") ? 0x42 : !strcmp(t[1], "47") ? 0x47 : 0x45;
        if (r[0] == 0x42) len = 54;
        if (!strcmp(t[1], "short")) len = 40;
        int16_t words[6] = { 1000, -2000, 4000, 100, -200, 300 };
        for (int i = 0; i < 6; i++) { r[34 + 2 * i] = (uint8_t)(words[i] & 0xFF); r[35 + 2 * i] = (uint8_t)((uint16_t)words[i] >> 8); }
        mcl_motion_sample a, g; memset(&a, 0x5A, sizeof a); mcl_motion_sample a0 = a;
        mcl_status st = mcl_parse_steam_imu(r, len, &a, &g);
        if (st) { LOG("imu %s -> invalid", t[1]); LOG("[c] imu %s -> %s untouched=%d", t[1], status_name(st), !memcmp(&a, &a0, sizeof a)); return; }
        LOG("imu %s accel=%u:%.4f,%.4f,%.4f gyro=%u:%.4f,%.4f,%.4f", t[1], a.sensor, (double)a.x, (double)a.y, (double)a.z,
            g.sensor, (double)g.x, (double)g.y, (double)g.z);
    } else if (!strcmp(c, "haptic-size")) {
        size_t size = 0; uint8_t id = (uint8_t)strtol(t[1], NULL, 16);
        mcl_status st = mcl_steam_haptic_report_size(id, &size);
        if (st) LOG("haptic-size %s -> none", t[1]); else LOG("haptic-size %s -> %zu", t[1], size);
    } else if (!strcmp(c, "haptic-valid")) {
        uint8_t b[64]; size_t len = strcmp(t[1], "-") ? unhex(t[1], b) : 0; int32_t v = -7;
        mcl_status st = mcl_steam_haptic_report_is_valid(len ? b : NULL, len, &v);
        if (st) LOG("[c] haptic-valid %s -> %s", t[1], status_name(st)); else LOG("haptic-valid %s -> %d", t[1], v);
    } else if (!strcmp(c, "battery-report")) {
        uint8_t r[15] = { 0x43, (uint8_t)atoi(t[1]), (uint8_t)atoi(t[2]) }; uint8_t st = 0, pct = 0;
        mcl_status s = mcl_parse_steam_battery(r, 15, &st, &pct);
        if (s) LOG("battery-report -> invalid"); else LOG("battery-report %s %s -> state=%u pct=%u", t[1], t[2], st, pct);
    } else if (!strcmp(c, "link")) {
        const char *k = t[1]; int32_t status = -1; mcl_status st = MCL_OK;
        if (!strcmp(k, "new")) {
            mcl_ble_gatt g = { sizeof g, MCL_ABI_VERSION, NULL, gatt_write_feature, gatt_read, gatt_output, gatt_event, gatt_dispose };
            st = mcl_ble_link_create((uint64_t)atoll(t[2]), &g, 1, 0, 0, &link_ref);
            if (st) LOG("[c] link new -> %s", status_name(st));
            return;
        } else if (!strcmp(k, "notify")) {
            uint8_t payload[45] = {0}; st = mcl_ble_link_notified(link_ref, 0x45, payload, 45, atof(t[2]));
            if (st) LOG("[c] link notify -> %s", status_name(st));
            return;
        } else if (!strcmp(k, "written")) st = mcl_ble_link_feature_written(link_ref, atoi(t[2]), atof(t[3]), &status);
        else if (!strcmp(k, "read")) {
            uint8_t b[64]; size_t len = 0; int has = strcmp(t[2], "nil") != 0; if (has) len = unhex(t[2], b);
            st = mcl_ble_link_feature_read(link_ref, b, len, has, atof(t[3]), &status);
        }
        else if (!strcmp(k, "tick")) st = mcl_ble_link_tick(link_ref, atof(t[2]), &status);
        else if (!strcmp(k, "rumble")) st = mcl_ble_link_rumble(link_ref, (uint16_t)atoi(t[2]), (uint16_t)atoi(t[3]), atof(t[4]), &status);
        else if (!strcmp(k, "haptic")) { uint8_t b[64]; size_t len = unhex(t[2], b); st = mcl_ble_link_haptic(link_ref, b, len, atof(t[3]), &status); }
        else if (!strcmp(k, "settings")) {
            uint8_t b[64]; size_t len = strcmp(t[3], "-") ? unhex(t[3], b) : 0;
            st = mcl_ble_link_host_settings(link_ref, (uint8_t)atoi(t[2]), b, len, atof(t[4]), &status);
        }
        else if (!strcmp(k, "output")) st = mcl_ble_link_output_written(link_ref, atoi(t[2]), atof(t[3]), &status);
        else if (!strcmp(k, "motion") || !strcmp(k, "resume") || !strcmp(k, "restore") || !strcmp(k, "destroy")) {
            int32_t queued = -7;
            st = !strcmp(k, "motion") ? mcl_ble_link_set_motion_rate(link_ref, (uint8_t)atoi(t[2]), (uint16_t)atoi(t[3])) :
                 !strcmp(k, "resume") ? mcl_ble_link_resume_input(link_ref, (uint64_t)atoll(t[2])) :
                 !strcmp(k, "restore") ? mcl_ble_link_restore(link_ref, &queued) : mcl_ble_link_destroy(link_ref);
            if (!strcmp(k, "destroy")) LOG("[c] link destroy -> %s", status_name(st));
            else if (st) LOG("[c] link %s -> %s", k, status_name(st));
            else if (!strcmp(k, "restore")) LOG("link restore -> queued=%d", queued);
            return;
        }
        else if (!strcmp(k, "destroy-in-gatt")) { destroy_link_in_gatt = 1; return; }
        else if (!strcmp(k, "flow-destroy-in-gatt")) { destroy_flow_in_gatt = 1; return; }
        if (st) LOG("[c] link %s -> %s", k, status_name(st)); else LOG("link %s -> %s", k, link_status(status));
    } else {
        fprintf(stderr, "unknown step %s\n", c); exit(2);
    }
}

static int is_c_only(const char *path) {
    FILE *f = fopen(path, "r"); char line[256]; int c = 0;
    while (f && fgets(line, sizeof line, f)) if (!strncmp(line, "@runners c", 10)) c = 1;
    if (f) fclose(f);
    return c;
}

static void run_scenario(const char *path) {
    log_len = 0; if (log_buf) log_buf[0] = 0;
    reset_state();
    FILE *f = fopen(path, "r"); if (!f) { perror(path); exit(2); }
    char line[512];
    while (fgets(line, sizeof line, f)) {
        char *hash = strchr(line, '#'); if (hash) *hash = 0;
        char *tok[32]; int n = 0;
        for (char *p = strtok(line, " \t\r\n"); p && n < 32; p = strtok(NULL, " \t\r\n")) tok[n++] = p;
        if (n == 0 || tok[0][0] == '@') continue;
        if (!strcmp(tok[0], "c:")) { if (n == 1) continue; step(tok + 1, n - 1); continue; } /* a C-facade-only step */
        step(tok, n);
    }
    fclose(f);
    drain();
}

static char *read_file(const char *path) {
    FILE *f = fopen(path, "r"); if (!f) return NULL;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    char *b = malloc((size_t)n + 1); fread(b, 1, (size_t)n, f); b[n] = 0; fclose(f); return b;
}

static int cmp(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

int main(int argc, char **argv) {
    if (!pthread_main_np()) { fprintf(stderr, "must run on the main thread\n"); return 2; }
    if (mcl_abi_version() != MCL_ABI_VERSION) { fprintf(stderr, "ABI mismatch\n"); return 2; }
    if (argc == 3 && !strcmp(argv[1], "--print")) { run_scenario(argv[2]); fputs(log_buf ? log_buf : "", stdout); free(log_buf); return 0; }
    if (argc != 3 || strcmp(argv[1], "--check")) { fprintf(stderr, "usage: %s --check <corpus-dir> | --print <file>\n", argv[0]); return 2; }
    DIR *d = opendir(argv[2]); if (!d) { perror(argv[2]); return 2; }
    char *names[128]; int count = 0; struct dirent *e;
    while ((e = readdir(d)) && count < 128) { size_t l = strlen(e->d_name); if (l > 9 && !strcmp(e->d_name + l - 9, ".scenario")) names[count++] = strdup(e->d_name); }
    closedir(d);
    qsort(names, (size_t)count, sizeof(char *), cmp);
    int failures = 0;
    for (int i = 0; i < count; i++) {
        char path[1024], golden[1024];
        snprintf(path, sizeof path, "%s/%s", argv[2], names[i]);
        snprintf(golden, sizeof golden, "%s/%.*s.golden", argv[2], (int)(strlen(names[i]) - 9), names[i]);
        run_scenario(path);
        char *expected = read_file(golden);
        int ok = expected && !strcmp(expected, log_buf ? log_buf : "");
        printf("%s %s%s\n", ok ? "PASS" : "FAIL", names[i], is_c_only(path) ? " (C only)" : " (both)");
        if (!ok) { failures++; printf("--- expected\n%s--- actual\n%s", expected ? expected : "(missing golden)\n", log_buf ? log_buf : ""); }
        free(expected);
        free(names[i]);
    }
    free(log_buf);
    printf("C runner: %d scenarios, %d failures\n", count, failures);
    return failures ? 1 : 0;
}
