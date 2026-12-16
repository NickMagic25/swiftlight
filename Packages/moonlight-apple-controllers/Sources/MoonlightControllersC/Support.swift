import Foundation
import CMoonlightControllers
import MoonlightControllerCore
import MoonlightAppleControllers

// Thin C facade support: thread gate and fixed-width value mirrors. Behavior stays in the Swift
// engine (MoonlightAppleControllers) and Core; this file only converts values.

/// A value carried across an isolation boundary whose synchronization is documented at its use.
struct Unchecked<T>: @unchecked Sendable { let value: T }

let abiVersion: UInt32 = 1

/// Ordinary entry: physical main thread first (before touching any state), then the facade's
/// re-entrancy rule, then MainActor isolation for the engine.
@inline(__always)
func onMain(_ body: @MainActor () -> mcl_status) -> mcl_status {
    guard pthread_main_np() == 1 else { return MCL_WRONG_THREAD }
    return MainActor.assumeIsolated {
        if Registry.shared.presentationDepth > 0 { return MCL_REENTRANT_CALL }
        return body()
    }
}

/// The same gate for an entry that borrows pointers: they are handed to the main-actor body
/// explicitly, in a box, because region checking cannot see that the body runs on the calling
/// thread within the call (the gate above guarantees it). The box never leaves the call.
func onMain<Args>(_ args: Args, _ body: @MainActor (Args) -> mcl_status) -> mcl_status {
    guard pthread_main_np() == 1 else { return MCL_WRONG_THREAD }
    let box = Unchecked(value: args)
    return MainActor.assumeIsolated {
        if Registry.shared.presentationDepth > 0 { return MCL_REENTRANT_CALL }
        return body(box.value)
    }
}

@inline(__always)
func versionOK(_ size: UInt32, _ version: UInt32, _ expected: Int) -> Bool {
    version == abiVersion && Int(size) >= expected
}

// MARK: Values

extension mcl_input_state {
    init(_ s: ControllerInputState) {
        self.init(buttons: s.buttons.rawValue, left_trigger: s.leftTrigger, right_trigger: s.rightTrigger,
                  left_x: s.leftX, left_y: s.leftY, right_x: s.rightX, right_y: s.rightY)
    }
}

extension mcl_device {
    init(_ d: ControllerDevice) {
        var route: UInt8 = UInt8(MCL_ROUTE_GAME_CONTROLLER), transport: UInt8 = 0
        if case .nativeSteam(let t) = d.route { route = UInt8(MCL_ROUTE_NATIVE_STEAM); transport = t.rawValue }
        let kind: Int32 = switch d.kind {
        case .steamController: MCL_KIND_STEAM_CONTROLLER
        case .xbox: MCL_KIND_XBOX
        case .dualSense: MCL_KIND_DUALSENSE
        case .dualShock4: MCL_KIND_DUALSHOCK4
        case .nintendo: MCL_KIND_NINTENDO
        case .other: MCL_KIND_OTHER
        }
        self.init(route: route, transport: transport, kind: UInt8(kind), features: d.features.rawValue, buttons: d.buttons.rawValue)
    }
}

extension mcl_presentation {
    init(_ p: ControllerPresentation) {
        let touch: Int32 = switch p.touch {
        case .none: MCL_PRESENT_TOUCH_NONE
        case .separatePads: MCL_PRESENT_TOUCH_SEPARATE
        case .combinedSurface: MCL_PRESENT_TOUCH_COMBINED
        }
        self.init(buttons: p.buttons.rawValue, touch: UInt8(touch), motion: p.motion ? 1 : 0, battery: p.battery ? 1 : 0,
                  steam_attributes: p.steamAttributes ? 1 : 0)
    }
    var value: ControllerPresentation {
        let t: ControllerPresentation.Touch = switch Int32(touch) {
        case MCL_PRESENT_TOUCH_SEPARATE: .separatePads
        case MCL_PRESENT_TOUCH_COMBINED: .combinedSurface
        default: .none
        }
        return ControllerPresentation(buttons: ControllerButtons(rawValue: buttons), touch: t, motion: motion != 0,
                                      battery: battery != 0, steamAttributes: steam_attributes != 0)
    }
}

extension mcl_touch {
    init(_ t: ControllerTouch) {
        self.init(phase: t.phase.rawValue, surface: t.surface, finger: t.finger, x: t.x, y: t.y, pressure: t.pressure)
    }
}

extension mcl_motion_sample {
    init(_ s: MotionSample) { self.init(sensor: s.sensor.rawValue, x: s.x, y: s.y, z: s.z) }
    var value: MotionSample? {
        guard let sensor = MotionSensor(rawValue: sensor) else { return nil }
        return MotionSample(sensor: sensor, x: x, y: y, z: z)
    }
}

private func fixedString(_ value: String?) -> (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                                               CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar) {
    var bytes = [CChar](repeating: 0, count: 16)
    for (i, b) in (value ?? "").utf8.prefix(15).enumerated() { bytes[i] = CChar(bitPattern: b) }
    return (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])
}

private func readFixed<T>(_ tuple: T) -> String? {
    withUnsafeBytes(of: tuple) { raw in
        let bytes = raw.prefix(15).prefix { $0 != 0 }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }
}

extension mcl_steam_attributes {
    init(_ a: SteamControllerAttributes) {
        self.init()
        transport = a.transport.rawValue
        var present: UInt32 = 0
        func set(_ v: UInt32?, _ bit: Int32, _ store: (UInt32) -> Void) { if let v { store(v); present |= UInt32(bit) } }
        set(a.firmwareBuildTime, Int32(MCL_ATTR_FIRMWARE_BUILD_TIME)) { firmware_build_time = $0 }
        set(a.bootloaderBuildTime, Int32(MCL_ATTR_BOOTLOADER_BUILD_TIME)) { bootloader_build_time = $0 }
        set(a.boardRevision, Int32(MCL_ATTR_BOARD_REVISION)) { board_revision = $0 }
        set(a.capabilities, Int32(MCL_ATTR_CAPABILITIES)) { capabilities = $0 }
        set(a.radioFirmwareBuildTime, Int32(MCL_ATTR_RADIO_FIRMWARE_BUILD_TIME)) { radio_firmware_build_time = $0 }
        set(a.dongleFirmwareBuildTime, Int32(MCL_ATTR_DONGLE_FIRMWARE_BUILD_TIME)) { dongle_firmware_build_time = $0 }
        if a.buildID != nil { present |= UInt32(MCL_ATTR_BUILD_ID) }
        if a.unitSerial != nil { present |= UInt32(MCL_ATTR_UNIT_SERIAL) }
        if a.boardSerial != nil { present |= UInt32(MCL_ATTR_BOARD_SERIAL) }
        build_id = fixedString(a.buildID); unit_serial = fixedString(a.unitSerial); board_serial = fixedString(a.boardSerial)
        self.present = present
    }
    var value: SteamControllerAttributes? {
        guard let t = SteamControllerAttributes.Transport(rawValue: transport) else { return nil }
        var a = SteamControllerAttributes(transport: t)
        func has(_ bit: Int32) -> Bool { present & UInt32(bit) != 0 }
        if has(Int32(MCL_ATTR_FIRMWARE_BUILD_TIME)) { a.firmwareBuildTime = firmware_build_time }
        if has(Int32(MCL_ATTR_BOOTLOADER_BUILD_TIME)) { a.bootloaderBuildTime = bootloader_build_time }
        if has(Int32(MCL_ATTR_BOARD_REVISION)) { a.boardRevision = board_revision }
        if has(Int32(MCL_ATTR_CAPABILITIES)) { a.capabilities = capabilities }
        if has(Int32(MCL_ATTR_RADIO_FIRMWARE_BUILD_TIME)) { a.radioFirmwareBuildTime = radio_firmware_build_time }
        if has(Int32(MCL_ATTR_DONGLE_FIRMWARE_BUILD_TIME)) { a.dongleFirmwareBuildTime = dongle_firmware_build_time }
        if has(Int32(MCL_ATTR_BUILD_ID)) { a.buildID = readFixed(build_id) }
        if has(Int32(MCL_ATTR_UNIT_SERIAL)) { a.unitSerial = readFixed(unit_serial) }
        if has(Int32(MCL_ATTR_BOARD_SERIAL)) { a.boardSerial = readFixed(board_serial) }
        return a
    }
}

extension mcl_steam_report {
    init(_ r: SteamControllerReport) {
        self.init()
        state = mcl_input_state(r.state)
        if let p = r.leftPad { has_left_pad = 1; left_pad = mcl_pad_contact(x: p.x, y: p.y, pressure: p.pressure) }
        if let p = r.rightPad { has_right_pad = 1; right_pad = mcl_pad_contact(x: p.x, y: p.y, pressure: p.pressure) }
    }
}

extension mcl_trigger_effect {
    private var zoneArray: [Float] { withUnsafeBytes(of: zones) { Array($0.bindMemory(to: Float.self)) } }
    /// nil + true: unchanged. nil + false: malformed kind.
    var value: (AdaptiveTriggerEffect?, Bool) {
        switch Int32(kind) {
        case MCL_TRIGGER_UNCHANGED: (nil, true)
        case MCL_TRIGGER_OFF: (.off, true)
        case MCL_TRIGGER_FEEDBACK: (.feedback(strengths: zoneArray), true)
        case MCL_TRIGGER_WEAPON: (.weapon(start: start, end: end, strength: strength), true)
        case MCL_TRIGGER_VIBRATION: (.vibration(amplitudes: zoneArray, frequency: frequency), true)
        default: (nil, false)
        }
    }
}

func bytesArray(_ pointer: UnsafePointer<UInt8>?, _ count: Int) -> [UInt8]? {
    if count == 0 { return [] }
    guard let pointer else { return nil }
    return Array(UnsafeBufferPointer(start: pointer, count: count))
}

extension mcl_feedback {
    /// The engine's feedback value; nil when the request is malformed for the C ABI itself.
    var value: ControllerFeedback? {
        switch Int32(kind) {
        case MCL_FEEDBACK_RUMBLE: return .rumble(low: low, high: high)
        case MCL_FEEDBACK_TRIGGER_RUMBLE: return .triggerRumble(left: low, right: high)
        case MCL_FEEDBACK_STEAM_HAPTIC:
            guard let report = bytesArray(bytes, count) else { return nil }
            return .steamHaptic(report)
        case MCL_FEEDBACK_STEAM_SETTINGS:
            guard let triples = bytesArray(bytes, count) else { return nil }
            return .steamSettings(command: command, triples: triples)
        case MCL_FEEDBACK_MOTION_RATE:
            guard let s = MotionSensor(rawValue: sensor) else { return nil }
            return .motionRate(s, hz: hz)
        case MCL_FEEDBACK_LIGHT: return .light(red: red, green: green, blue: blue)
        case MCL_FEEDBACK_ADAPTIVE_TRIGGERS:
            let (l, lok) = left_trigger.value, (r, rok) = right_trigger.value
            guard lok, rok else { return nil }
            return .adaptiveTriggers(left: l, right: r)
        default: return nil
        }
    }
}

extension mcl_feedback_outcome {
    init(_ result: ControllerFeedbackResult) {
        func route(_ r: ControllerFeedbackResult.Route) -> (UInt32, UInt64) {
            switch r {
            case .nativeSteam(let c): (UInt32(MCL_FEEDBACK_ROUTE_NATIVE_STEAM), c)
            case .gameController: (UInt32(MCL_FEEDBACK_ROUTE_GAME_CONTROLLER), 0)
            // Never returned to a C client: its manager has no DualSense HID link, and ABI 1
            // has no raw DualSense trigger feedback. ABI 1 has no constant for this route.
            case .nativeDualSense: (UInt32(MCL_FEEDBACK_ROUTE_NONE), 0)
            }
        }
        switch result {
        case .accepted(let r): let (k, c) = route(r); self.init(result: MCL_FEEDBACK_ACCEPTED, route: k, connection: c)
        case .paused: self.init(result: MCL_FEEDBACK_PAUSED, route: 0, connection: 0)
        case .unsupported: self.init(result: MCL_FEEDBACK_UNSUPPORTED, route: 0, connection: 0)
        case .invalid: self.init(result: MCL_FEEDBACK_INVALID, route: 0, connection: 0)
        case .detached: self.init(result: MCL_FEEDBACK_DETACHED, route: 0, connection: 0)
        case .ended: self.init(result: MCL_FEEDBACK_ENDED, route: 0, connection: 0)
        }
    }
}

func delivery(_ raw: Int32) -> ControllerDelivery {
    switch raw {
    case MCL_DELIVERY_ACCEPTED: .accepted
    case MCL_DELIVERY_BLOCKED: .blocked
    case MCL_DELIVERY_UNSUPPORTED: .unsupported
    default: .failed
    }
}

// MARK: UUIDs and Bluetooth flow values (Core)

extension mcl_uuid {
    init(_ id: UUID) {
        self.init()
        withUnsafeMutableBytes(of: &bytes) { $0.copyBytes(from: withUnsafeBytes(of: id.uuid) { Array($0) }) }
    }
    var value: UUID {
        withUnsafeBytes(of: bytes) { raw in
            var u = UUID().uuid
            withUnsafeMutableBytes(of: &u) { $0.copyBytes(from: raw) }
            return UUID(uuid: u)
        }
    }
}

func flowAuthorization(_ raw: UInt32) -> SteamControllerBluetoothFlow.Authorization? {
    switch Int32(raw) {
    case MCL_BLE_AUTH_NOT_DETERMINED: .notDetermined
    case MCL_BLE_AUTH_ALLOWED: .allowed
    case MCL_BLE_AUTH_DENIED: .denied
    case MCL_BLE_AUTH_RESTRICTED: .restricted
    default: nil
    }
}

func rawAuthorization(_ a: SteamControllerBluetoothFlow.Authorization) -> UInt32 {
    let raw: Int32 = switch a {
    case .notDetermined: MCL_BLE_AUTH_NOT_DETERMINED
    case .allowed: MCL_BLE_AUTH_ALLOWED
    case .denied: MCL_BLE_AUTH_DENIED
    case .restricted: MCL_BLE_AUTH_RESTRICTED
    }
    return UInt32(raw)
}

extension mcl_ble_flow_event {
    var value: SteamControllerBluetoothFlow.Event? {
        let p = peripheral.value
        switch Int32(kind) {
        case MCL_BLE_EV_CONNECT_TAPPED: return .connectTapped
        case MCL_BLE_EV_CANCEL_TAPPED: return .cancelTapped
        case MCL_BLE_EV_DISCONNECT_TAPPED: return .disconnectTapped
        case MCL_BLE_EV_CHOSE: return .chose(p)
        case MCL_BLE_EV_MANAGER_STATE:
            let power: SteamControllerBluetoothFlow.Power
            switch Int32(self.power) {
            case MCL_BLE_POWER_UNKNOWN: power = .unknown
            case MCL_BLE_POWER_ON: power = .on
            case MCL_BLE_POWER_OFF: power = .off
            case MCL_BLE_POWER_UNSUPPORTED: power = .unsupported
            default: return nil
            }
            guard let auth = flowAuthorization(authorization) else { return nil }
            return .managerState(power, auth)
        case MCL_BLE_EV_RETRIEVED:
            if count == 0 { return .retrieved([]) }
            guard let peripherals else { return nil }
            return .retrieved(UnsafeBufferPointer(start: peripherals, count: count).map(\.value))
        case MCL_BLE_EV_DISCOVERED: return .discovered(p)
        case MCL_BLE_EV_CHOICE_DUE: return .choiceDue
        case MCL_BLE_EV_SCAN_ENDED: return .scanEnded
        case MCL_BLE_EV_FIRST_INPUT: return .firstInput(p)
        case MCL_BLE_EV_CONNECT_FAILED: return .connectFailed(p)
        case MCL_BLE_EV_DISCONNECTED: return .disconnected(p)
        case MCL_BLE_EV_PAIRING_TIMEOUT: return .pairingTimeout(p)
        case MCL_BLE_EV_RECONNECT_WINDOW_ENDED: return .reconnectWindowEnded(p)
        case MCL_BLE_EV_OUTPUT_RETIRED: return .outputRetired
        case MCL_BLE_EV_AUTHORIZATION:
            guard let auth = flowAuthorization(authorization) else { return nil }
            return .authorization(auth)
        case MCL_BLE_EV_BECAME_ACTIVE: return .becameActive
        case MCL_BLE_EV_STREAM_STARTING: return .streamStarting
        case MCL_BLE_EV_ENTERED_BACKGROUND: return .enteredBackground
        default: return nil
        }
    }
}

extension mcl_ble_flow_command {
    init(_ c: SteamControllerBluetoothFlow.Command) {
        self.init()
        let k: Int32
        switch c {
        case .createManager: k = MCL_BLE_CMD_CREATE_MANAGER
        case .retrieve(let quiet): k = MCL_BLE_CMD_RETRIEVE; flag = quiet ? 1 : 0
        case .scan: k = MCL_BLE_CMD_SCAN
        case .stopScan: k = MCL_BLE_CMD_STOP_SCAN
        case .scheduleChoice: k = MCL_BLE_CMD_SCHEDULE_CHOICE
        case .connect(let id): k = MCL_BLE_CMD_CONNECT; peripheral = mcl_uuid(id)
        case .cancelConnection(let id): k = MCL_BLE_CMD_CANCEL_CONNECTION; peripheral = mcl_uuid(id)
        case .schedulePairingTimeout(let id): k = MCL_BLE_CMD_SCHEDULE_PAIRING_TIMEOUT; peripheral = mcl_uuid(id)
        case .scheduleReconnectWindow(let id): k = MCL_BLE_CMD_SCHEDULE_RECONNECT_WINDOW; peripheral = mcl_uuid(id)
        case .remember(let id): k = MCL_BLE_CMD_REMEMBER; peripheral = mcl_uuid(id)
        case .setUserDisconnected(let v): k = MCL_BLE_CMD_SET_USER_DISCONNECTED; flag = v ? 1 : 0
        }
        kind = UInt32(k)
    }
}

extension mcl_ble_display {
    init(_ d: SteamControllerBluetoothDisplay) {
        self.init()
        let s: Int32
        switch d {
        case .permissionNotAsked: s = MCL_BLE_PERMISSION_NOT_ASKED
        case .notConnected: s = MCL_BLE_NOT_CONNECTED
        case .looking: s = MCL_BLE_LOOKING
        case .choosing(let c): s = MCL_BLE_CHOOSING; count = Int32(c)
        case .connecting: s = MCL_BLE_CONNECTING
        case .connected(let stopped): s = MCL_BLE_CONNECTED; vibration_stopped = stopped ? 1 : 0
        case .reconnecting: s = MCL_BLE_RECONNECTING
        case .notFound: s = MCL_BLE_NOT_FOUND
        case .couldNotConnect: s = MCL_BLE_COULD_NOT_CONNECT
        case .disconnectedByUser: s = MCL_BLE_DISCONNECTED_BY_USER
        case .bluetoothOff: s = MCL_BLE_BLUETOOTH_OFF
        case .denied: s = MCL_BLE_DENIED
        case .restricted: s = MCL_BLE_RESTRICTED
        case .unsupported: s = MCL_BLE_UNSUPPORTED
        }
        state = UInt32(s)
    }
}

