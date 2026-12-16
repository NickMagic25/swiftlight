// SPDX-License-Identifier: GPL-3.0-or-later
// Valve 2026 Steam Controller IMU, battery, haptic output, settings and attribute contracts,
// adapted from Nonary/moonlight-qt revision 61cff94a0af7d3f2db7cb8819cba5f15e8619156,
// app/streaming/input/steamcontroller/ (steamcontrollercore.cpp, steamcontrollerlink.cpp,
// steamcontrollerattributes.cpp, steamcontrollerprotocol.h).
import Foundation

public enum MotionSensor: UInt8, Sendable, CaseIterable {
    case accelerometer = 1, gyroscope = 2
}

/// GameStream battery states (LI_BATTERY_STATE_*).
public enum ControllerBatteryState: UInt8, Sendable {
    case unknown = 0, notPresent = 1, discharging = 2, charging = 3, notCharging = 4, full = 5
}

/// Accelerometer in m/s² including gravity, gyroscope in degrees per second, in the
/// GameStream (SDL) axis convention.
public struct MotionSample: Sendable, Equatable {
    public let sensor: MotionSensor
    public let x, y, z: Float
    public init(sensor: MotionSensor, x: Float, y: Float, z: Float) {
        self.sensor = sensor; self.x = x; self.y = y; self.z = z
    }
    public static func zero(_ sensor: MotionSensor) -> Self { .init(sensor: sensor, x: 0, y: 0, z: 0) }
}

public enum SteamControllerIMU {
    public static let gyroDegreesPerCount: Float = 2000 / 32768
    public static let accelMetersPerSecondSquaredPerCount: Float = 2 * 9.80665 / 32768

    /// Raw IMU words sit at the same place in state reports 0x42, 0x45 and 0x47: accel at
    /// bytes 34/36/38, gyro at 40/42/44 (signed little-endian). Device axes map to
    /// GameStream as (x, z, −y); Vibepollo maps them back (X=x, Y=−z, Z=y).
    /// The firmware reports zeros unless IMU mode 48 is raw (0x18).
    public static func samples(_ bytes: UnsafeBufferPointer<UInt8>) -> (accelerometer: MotionSample, gyroscope: MotionSample)? {
        guard let id = bytes.first else { return nil }
        switch id {
        case 0x42: guard bytes.count >= 54 else { return nil }
        case 0x45, 0x47: guard bytes.count >= 46 else { return nil }
        default: return nil
        }
        func s16(_ offset: Int) -> Float {
            Float(Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8))
        }
        let a = accelMetersPerSecondSquaredPerCount, g = gyroDegreesPerCount
        return (MotionSample(sensor: .accelerometer, x: s16(34) * a, y: s16(38) * a, z: -s16(36) * a),
                MotionSample(sensor: .gyroscope, x: s16(40) * g, y: s16(44) * g, z: -s16(42) * g))
    }
}

/// The host's requested report rate per sensor. A zero rate stops it. Within one period a
/// sample is dropped; an identical sample is dropped at any time after the first.
public struct MotionRateGate: Sendable, Equatable {
    private var periodMs: [UInt64] = [0, 0]
    private var last: [MotionSample?] = [nil, nil]
    private var lastTimeMs: [UInt64] = [0, 0]

    public init() {}

    private static func slot(_ sensor: MotionSensor) -> Int { sensor == .accelerometer ? 0 : 1 }

    public mutating func setRate(_ sensor: MotionSensor, hz: UInt16) {
        let i = Self.slot(sensor)
        periodMs[i] = hz == 0 ? 0 : (1000 + UInt64(hz) - 1) / UInt64(hz)
        last[i] = nil
    }
    public func isActive(_ sensor: MotionSensor) -> Bool { periodMs[Self.slot(sensor)] != 0 }
    public var isAnyActive: Bool { periodMs.contains { $0 != 0 } }
    /// Whether a nonzero gyroscope sample was the last one delivered.
    public var deliveredMotion: Bool {
        guard let gyro = last[1] else { return false }
        return gyro.x != 0 || gyro.y != 0 || gyro.z != 0
    }
    /// Forget delivered samples so the next one passes (a new input route).
    public mutating func resetSamples() { last = [nil, nil] }
    /// Forget one sensor's delivered sample (the consumer did not take it), so the next sample
    /// passes even if unchanged.
    public mutating func forget(_ sensor: MotionSensor) { last[Self.slot(sensor)] = nil }

    public mutating func admit(_ sample: MotionSample, nowMs: UInt64) -> Bool {
        let i = Self.slot(sample.sensor)
        guard periodMs[i] != 0 else { return false }
        if let previous = last[i] {
            if nowMs < lastTimeMs[i] + periodMs[i] || previous == sample { return false }
        }
        last[i] = sample; lastTimeMs[i] = nowMs
        return true
    }
}

/// Input report 0x43: [0x43][charge state][percent]… (15 bytes).
public struct SteamControllerBattery: Sendable, Equatable {
    public static let reportID: UInt8 = 0x43
    public let state: ControllerBatteryState
    /// Nil when no reading is available: sent as the protocol's unknown percentage (0xFF), so the
    /// host keeps its own value instead of showing an empty battery.
    public let percent: UInt8?

    public init(state: ControllerBatteryState, percent: UInt8?) { self.state = state; self.percent = percent.map { min($0, 100) } }

    public init?(bytes: UnsafeBufferPointer<UInt8>) {
        guard bytes.count >= 15, bytes[0] == 0x43 else { return nil }
        // Firmware EChargeState: 0 reset, 1 discharging, 2 charging, 3 source validate, 4 done.
        state = switch bytes[1] {
        case 1: .discharging
        case 2, 3: .charging
        case 4: .full
        default: .unknown
        }
        percent = min(bytes[2], 100)
    }
}

public enum SteamHapticReport {
    public static let rumble: UInt8 = 0x80, pulse: UInt8 = 0x81, command: UInt8 = 0x82
    public static let lfoTone: UInt8 = 0x83, logSweep: UInt8 = 0x84, script: UInt8 = 0x85

    /// Exact output report length by id, or nil for any other id.
    public static func size(_ id: UInt8) -> Int? {
        switch id {
        case rumble, lfoTone: 10
        case pulse: 8
        case command, script: 4
        case logSweep: 9
        default: nil
        }
    }

    public static func isValid(_ report: [UInt8]) -> Bool {
        guard let id = report.first, size(id) == report.count else { return false }
        // Pulse and command address a pad side 0, 1 or 2 (both).
        return (id != pulse && id != command) || report[1] <= 2
    }

    /// A non-nil key names a stop (motors off, a pulse with zero repeat or on-time, command 0).
    public static func stopKey(_ report: [UInt8]) -> Int? {
        guard let id = report.first else { return nil }
        if id == rumble, report.count >= 10, report[4] == 0, report[5] == 0, report[7] == 0, report[8] == 0 { return Int(rumble) }
        if (id == pulse && report.count >= 8 && ((report[6] == 0 && report[7] == 0) || (report[2] == 0 && report[3] == 0)))
            || (id == command && report.count >= 4 && report[2] == 0) {
            return Int(id) << 8 | Int(report[1])
        }
        return nil
    }

    public static func rumbleReport(low: UInt16, high: UInt16) -> [UInt8] {
        [rumble, 0, 0, 0, UInt8(truncatingIfNeeded: low), UInt8(low >> 8), 0, UInt8(truncatingIfNeeded: high), UInt8(high >> 8), 0]
    }

    /// Written once when a capture ends: motors, both pads' pulse and command engines.
    public static let stopAll: [[UInt8]] = [rumbleReport(low: 0, high: 0)]
        + [0, 1].flatMap { side -> [[UInt8]] in [[pulse, side, 0, 0, 0, 0, 0, 0], [command, side, 0, 0]] }
}

public enum SteamControllerSettings {
    public static let featureReportID: UInt8 = 1, featureReportSize = 64
    public static let setValues: UInt8 = 0x87, loadDefaults: UInt8 = 0x8E
    public static let getAttributes: UInt8 = 0x83, getStringAttribute: UInt8 = 0xAE, getDeviceInfo: UInt8 = 0xF2
    public static let lizardMode: UInt8 = 9, imuMode: UInt8 = 48, steamWatchdog: UInt8 = 71
    public static let imuModeRaw: UInt8 = 0x18
    /// Ids the link owns (lizard, IMU, watchdog), the state report format and the pad click
    /// pressures. A host write never reaches the controller with these.
    public static let reserved: Set<UInt8> = [9, 48, 71, 49, 52, 53]

    public static func feature(_ command: UInt8, length: UInt8, payload: [UInt8] = []) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: featureReportSize)
        frame[0] = featureReportID; frame[1] = command; frame[2] = length
        for (i, byte) in payload.prefix(featureReportSize - 3).enumerated() { frame[3 + i] = byte }
        return frame
    }

    /// Lizard mode off and raw IMU on while captured (when motion is offered); the
    /// watchdog stays off so it never reverts these between keep-alives.
    public static func link(active: Bool, motion: Bool) -> [UInt8] {
        feature(setValues, length: 9, payload: [
            lizardMode, active ? 0 : 1, 0,
            imuMode, active && motion ? imuModeRaw : 0, 0,
            steamWatchdog, 0, 0])
    }

    /// Feature frames for one host write (Vibepollo 0x5505). Returns nil for a malformed
    /// write; an all-reserved write returns no frames. LOAD_DEFAULTS is followed by this
    /// link's own settings so lizard mode and the watchdog cannot come back.
    public static func hostWrite(command: UInt8, triples: [UInt8], motion: Bool) -> [[UInt8]]? {
        if command == loadDefaults {
            return triples.isEmpty ? [feature(loadDefaults, length: 0), link(active: true, motion: motion)] : nil
        }
        guard command == setValues, !triples.isEmpty, triples.count % 3 == 0, triples.count <= 61 else { return nil }
        var kept: [UInt8] = []
        for i in stride(from: 0, to: triples.count, by: 3) where !reserved.contains(triples[i]) {
            kept += triples[i..<i + 3]
        }
        return kept.isEmpty ? [] : [feature(setValues, length: UInt8(kept.count), payload: kept)]
    }

    /// The payload of a feature-1 reply to `command`, or nil when the reply is for another command.
    public static func replyPayload(_ reply: [UInt8], command: UInt8) -> [UInt8]? {
        guard reply.count >= 3, reply[0] == featureReportID, reply[1] == command else { return nil }
        return Array(reply[3..<min(reply.count, 3 + Int(reply[2]))])
    }
}

/// Values read from a real Steam Controller for the Vibepollo attributes packet.
/// Serials are protocol data for the host only: never log or export them.
public struct SteamControllerAttributes: Sendable, Equatable {
    public enum Transport: UInt8, Sendable { case usb = 0, bluetooth = 1, puck = 2 }
    public var transport: Transport
    public var firmwareBuildTime, bootloaderBuildTime, boardRevision, capabilities: UInt32?
    public var radioFirmwareBuildTime, dongleFirmwareBuildTime: UInt32?
    public var buildID, unitSerial, boardSerial: String?

    public init(transport: Transport) { self.transport = transport }

    public var isEmpty: Bool {
        firmwareBuildTime == nil && bootloaderBuildTime == nil && boardRevision == nil && capabilities == nil
            && radioFirmwareBuildTime == nil && dongleFirmwareBuildTime == nil && buildID == nil
            && unitSerial == nil && boardSerial == nil
    }

    /// The feature-1 queries, in Steam's order: attribute values, device info sub 0, unit and board serials.
    public static let queries: [(command: UInt8, frame: [UInt8])] = [
        (SteamControllerSettings.getAttributes, SteamControllerSettings.feature(SteamControllerSettings.getAttributes, length: 0)),
        (SteamControllerSettings.getDeviceInfo, SteamControllerSettings.feature(SteamControllerSettings.getDeviceInfo, length: 1, payload: [0])),
        (SteamControllerSettings.getStringAttribute, SteamControllerSettings.feature(SteamControllerSettings.getStringAttribute, length: 0x15, payload: [1])),
        (SteamControllerSettings.getStringAttribute, SteamControllerSettings.feature(SteamControllerSettings.getStringAttribute, length: 0x15, payload: [0])),
    ]

    private static func u32(_ p: ArraySlice<UInt8>) -> UInt32 {
        let b = Array(p.prefix(4))
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }
    private static func ascii(_ p: ArraySlice<UInt8>) -> String? {
        var out = ""
        for byte in p.prefix(16) {
            if byte == 0 || out.count == 15 { break }
            out.append((0x20...0x7E).contains(byte) ? Character(UnicodeScalar(byte)) : "?")
        }
        return out.isEmpty ? nil : out
    }

    /// GET_ATTRIBUTES_VALUES reply: 5-byte (tag, u32) pairs.
    public mutating func parseAttributeValues(_ p: [UInt8]) {
        var i = 0
        while i + 5 <= p.count {
            let value = Self.u32(p[(i + 1)...])
            switch p[i] {
            case 2: capabilities = value
            case 4: firmwareBuildTime = value
            case 5: radioFirmwareBuildTime = value
            case 8: dongleFirmwareBuildTime = value
            case 9: boardRevision = value
            case 10: bootloaderBuildTime = value
            default: break // 1 product id and 11 connection interval describe the link.
            }
            i += 5
        }
    }

    /// GET_DEVICE_INFO sub 0: [0][firmware u32][board u32][build id 16][unit serial 16].
    public mutating func parseDeviceInfo(_ p: [UInt8]) {
        guard p.count >= 25, p[0] == 0, let id = Self.ascii(p[9...]) else { return }
        buildID = id
        if firmwareBuildTime == nil { firmwareBuildTime = Self.u32(p[1...]) }
        if boardRevision == nil { boardRevision = Self.u32(p[5...]) }
        if p.count >= 41, unitSerial == nil, let serial = Self.ascii(p[25...]) { unitSerial = serial }
    }

    /// GET_STRING_ATTRIBUTE reply: [tag][ascii]; tag 1 unit serial, 0 board serial.
    public mutating func parseStringAttribute(_ p: [UInt8]) {
        guard p.count >= 2, let text = Self.ascii(p[1...]) else { return }
        switch p[0] {
        case 1: unitSerial = text
        case 0: boardSerial = text
        default: break
        }
    }
}

/// One link's haptic and settings output queue (moonlight-qt's budget): at most 32 entries,
/// at most 16 settings frames; the latest 0x80 replaces any queued one and each stop key is
/// coalesced; effects never evict stops or settings (a settings flood beyond 16 evicts the
/// oldest settings frame, so it stays bounded). One write at a time; failures back off
/// 40 ms doubling to 1 s, and three failures without a success retire the link.
public struct SteamControllerOutputQueue: Sendable {
    public struct Output: Sendable, Equatable {
        public let data: [UInt8]
        public let sequence: UInt64
        public let isSettings: Bool
    }
    public static let maxOutputs = 32, maxSettings = 16
    public static let retryMs: UInt64 = 40, maxRetryMs: UInt64 = 1000, failuresBeforeRetire = 3
    public static let rumbleTickMs: UInt64 = 40

    public private(set) var outputs: [Output] = []
    private var sequence: UInt64 = 0
    private var busy = false
    private var dueMs: UInt64?
    private var retryDelayMs = retryMs
    private var failures = 0
    private var struckSequence: UInt64?
    private var repeating: [UInt8]?
    private var rumbleDeadlineMs: UInt64 = 0, rumbleTickDueMs: UInt64 = 0
    private let rumbleHoldMs: UInt64

    public init(rumbleHoldMs: UInt64 = 500) { self.rumbleHoldMs = rumbleHoldMs }

    /// Accepts a valid haptic output report; a non-stop 0x80 is held and refreshed every
    /// 40 ms until `rumbleHoldMs` passes without a new one, then the motors stop.
    @discardableResult
    public mutating func haptic(_ report: [UInt8], nowMs: UInt64) -> Bool {
        guard SteamHapticReport.isValid(report) else { return false }
        if report[0] == SteamHapticReport.rumble {
            repeating = SteamHapticReport.stopKey(report) == nil ? report : nil
            rumbleDeadlineMs = nowMs + rumbleHoldMs
            rumbleTickDueMs = nowMs + Self.rumbleTickMs
        }
        enqueue(report, settings: false, nowMs: nowMs)
        return true
    }

    public mutating func settings(_ frame: [UInt8], nowMs: UInt64) { enqueue(frame, settings: true, nowMs: nowMs) }

    private mutating func enqueue(_ report: [UInt8], settings: Bool, nowMs: UInt64) {
        if settings {
            let queued = outputs.indices.filter { outputs[$0].isSettings }
            if queued.count >= Self.maxSettings, let oldest = queued.first { outputs.remove(at: oldest) }
        } else {
            let stop = SteamHapticReport.stopKey(report)
            outputs.removeAll { old in
                !old.isSettings && ((report[0] == SteamHapticReport.rumble && old.data[0] == SteamHapticReport.rumble)
                    || (stop != nil && SteamHapticReport.stopKey(old.data) == stop))
            }
        }
        if outputs.count >= Self.maxOutputs {
            guard let victim = outputs.firstIndex(where: { !$0.isSettings && SteamHapticReport.stopKey($0.data) == nil }) else { return }
            outputs.remove(at: victim)
        }
        sequence &+= 1
        outputs.append(Output(data: report, sequence: sequence, isSettings: settings))
        if dueMs == nil { dueMs = nowMs }
    }

    /// Advances the rumble hold and returns the next write to perform, if one is due.
    public mutating func next(nowMs: UInt64) -> Output? {
        if let held = repeating, nowMs >= rumbleTickDueMs {
            if nowMs >= rumbleDeadlineMs {
                repeating = nil
                enqueue(SteamHapticReport.rumbleReport(low: 0, high: 0), settings: false, nowMs: nowMs)
            } else {
                enqueue(held, settings: false, nowMs: nowMs)
                rumbleTickDueMs = nowMs + Self.rumbleTickMs
            }
        }
        guard !busy, let due = dueMs, nowMs >= due else { return nil }
        guard let front = outputs.first else { dueMs = nil; return nil }
        busy = true
        return front
    }

    public enum Completion: Equatable { case ok, failed, retire }

    /// Records the outcome of the write `next` returned. A failed stop is retained (retried
    /// with backoff); a failed effect or settings write is dropped.
    public mutating func finished(_ output: Output, success: Bool, nowMs: UInt64) -> Completion {
        busy = false
        var outcome = Completion.ok
        if success {
            failures = 0; struckSequence = nil; retryDelayMs = Self.retryMs
        } else if struckSequence != output.sequence {
            struckSequence = output.sequence
            outcome = recordFailure() ? .retire : .failed
        } else {
            outcome = .failed
        }
        if success || output.isSettings || SteamHapticReport.stopKey(output.data) == nil {
            outputs.removeAll { $0.sequence == output.sequence }
        }
        if outputs.isEmpty {
            dueMs = nil
        } else {
            dueMs = success ? nowMs : nowMs + retryDelayMs
            if !success { retryDelayMs = min(retryDelayMs * 2, Self.maxRetryMs) }
        }
        return outcome
    }

    /// Keep-alive settings writes share the failure budget. Returns true when the link should retire.
    public mutating func recordFailure() -> Bool {
        failures += 1
        return failures >= Self.failuresBeforeRetire
    }
    public mutating func recordSuccess() { failures = 0 }

    /// When `next` should be asked again, if anything is pending.
    public var nextDueMs: UInt64? {
        let drain = busy || outputs.isEmpty ? nil : dueMs
        let tick = repeating == nil ? nil : rumbleTickDueMs
        return [drain, tick].compactMap { $0 }.min()
    }
}

/// Generic GameController (GCMotion / GCDeviceBattery) conversions, matching SDL's Apple
/// joystick backend (libsdl-org/SDL 9a8de4ad52eb405b8a42fb15ed78b64d435c37e0,
/// src/joystick/apple/SDL_mfijoystick.m L1151-L1191): gyro (x, z, −y) and acceleration
/// −(x, y, z). GameController reports rad/s and multiples of G; GameStream wants deg/s and m/s².
public enum GameControllerSensors {
    public static let degreesPerRadian: Float = 180 / .pi
    public static let standardGravity: Float = 9.80665

    public static func gyroscope(x: Double, y: Double, z: Double) -> MotionSample {
        MotionSample(sensor: .gyroscope, x: Float(x) * degreesPerRadian, y: Float(z) * degreesPerRadian,
                     z: -Float(y) * degreesPerRadian)
    }
    public static func accelerometer(x: Double, y: Double, z: Double) -> MotionSample {
        MotionSample(sensor: .accelerometer, x: -Float(x) * standardGravity, y: -Float(y) * standardGravity,
                     z: -Float(z) * standardGravity)
    }

    /// GCDeviceBattery.State raw values: 0 discharging, 1 charging, 2 full, otherwise unknown.
    public static func battery(level: Float, stateRawValue: Int) -> SteamControllerBattery {
        let state: ControllerBatteryState = switch stateRawValue {
        case 0: .discharging
        case 1: .charging
        case 2: .full
        default: .unknown
        }
        // GCDeviceBattery defaults to level 0 with an unknown state: that is no reading, not empty.
        guard state != .unknown, level.isFinite, level >= 0 else { return SteamControllerBattery(state: state, percent: nil) }
        return SteamControllerBattery(state: state, percent: UInt8((min(level, 1) * 100).rounded()))
    }
}

/// Which manually activated sensor instances a route turned on, per player index. A route only
/// turns off the exact instance it turned on, never a replacement now at the same index.
public struct ManualSensorOwnership<Instance: AnyObject> {
    private var owned: [Int: Instance] = [:]
    public init() {}
    public mutating func activated(_ instance: Instance, index: Int) { owned[index] = instance }
    /// True when this route activated exactly `instance` at `index`; ownership ends.
    public mutating func release(_ instance: Instance, index: Int) -> Bool {
        guard let current = owned[index], current === instance else { return false }
        owned[index] = nil
        return true
    }
    /// The instance owned at `index`, whose controller is leaving it.
    public mutating func removeOwner(index: Int) -> Instance? { owned.removeValue(forKey: index) }
    public mutating func releaseAll() -> [Instance] {
        defer { owned = [:] }
        return Array(owned.values)
    }
}
