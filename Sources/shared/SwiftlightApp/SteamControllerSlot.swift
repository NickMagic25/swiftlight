import SwiftlightCore
import SwiftlightTransport

protocol SteamControllerOutput {
    func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> Bool
    func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                    leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16)
    func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> Bool
    @discardableResult func controllerMotion(index: UInt8, sensor: MotionSensor, x: Float, y: Float, z: Float) -> Bool
    @discardableResult func controllerBattery(index: UInt8, state: ControllerBatteryState, percent: UInt8?) -> Bool
    @discardableResult func steamControllerAttributes(index: UInt8, _ attributes: SteamControllerAttributes) -> Bool
}

extension StreamTransport: SteamControllerOutput {}

/// One native controller's host slot for a stream: it stays attached through input pauses
/// (focus loss) and is released only when the link or the stream ends. A PlayStation profile
/// presents the two physical pads as the two halves of a single virtual touchpad.
@MainActor final class SteamControllerSlot {
    let index: UInt8
    private let family: ControllerFamily
    private var admission: ControllerInputState.Admission
    private var previous: ControllerInputState?
    private var contacts = [SteamControllerReport.Contact?](repeating: nil, count: 2)
    private var heldTouches: [Bool]
    private let transport: SteamControllerAttributes.Transport
    private let offersMotion: Bool
    private let reportsBattery: Bool
    private var battery: SteamControllerBattery?
    private var attributes: SteamControllerAttributes?
    private var announced = false
    private var gyroMoving = false
    /// Sensors the host stopped (rate 0). Samples the reader queued before it saw the stop arrive
    /// here later; they are dropped so they cannot follow the terminal zero (R1 F1).
    private var stoppedSensors: Set<MotionSensor> = []
    /// Input paused (focus loss): the slot stays attached; reports only update `latest`.
    private(set) var paused = false
    /// After a resume (or a slot made from a stale report), no report is gameplay input until
    /// the source's baseline says which controls are held now. A gameplay change never
    /// becomes the baseline.
    private(set) var awaitingBaseline = false

    init(index: UInt8, profile: MacControllerProfile, initial: SteamControllerReport,
         transport: SteamControllerAttributes.Transport = .usb, offersMotion: Bool = true, reportsBattery: Bool = true) {
        self.index = index
        self.transport = transport
        self.offersMotion = offersMotion
        self.reportsBattery = reportsBattery
        family = profile.family(for: .steam)
        admission = .init(held: initial.state)
        heldTouches = [initial.leftPad != nil, initial.rightPad != nil]
    }

    /// Stops forwarding input while the host keeps this controller attached: held controls,
    /// pad contacts and a moving gyro are neutralized once.
    func pause(_ output: any SteamControllerOutput, mask: UInt16) {
        guard !paused else { return }
        release(output, mask: mask)
        previous = .neutral
        paused = true
    }

    /// Forwards input again. Controls and contacts held across the pause must be released
    /// before they count, so nothing jumps into the game.
    func resume() {
        guard paused else { return }
        paused = false
        awaitingBaseline = true
    }

    /// The slot was made from a report published before the current admission epoch.
    func requireBaseline() { awaitingBaseline = true }

    /// The source's current report for the resume being admitted: what it holds stays filtered
    /// until released. Nothing is sent. Returns false if no baseline was pending.
    @discardableResult func baseline(_ report: SteamControllerReport) -> Bool {
        guard !paused, awaitingBaseline else { return false }
        awaitingBaseline = false
        admission = .init(held: report.state)
        heldTouches = [report.leftPad != nil, report.rightPad != nil]
        return true
    }

    private var buttonMask: UInt32 {
        switch family {
        case .steam: SteamControllerReport.supportedButtons
        case .playStation: SteamControllerReport.supportedButtons & 0x0030ffff
        default: SteamControllerReport.supportedButtons & 0x002fffff
        }
    }

    /// Every bit names a path this slot implements for this link.
    var capabilities: UInt16 {
        let motion: UInt16 = offersMotion ? 0x10 | 0x20 : 0 // Accelerometer, gyroscope
        let battery: UInt16 = reportsBattery ? 0x40 : 0
        switch family {
        case .steam:
            // Battery, native haptics 0x5504 and attributes; the settings relay only on
            // Bluetooth LE, where the controller boots with firmware defaults.
            return SteamControllerReport.steamCapabilities | motion | battery | 0x0800 | 0x4000
                | (transport == .bluetooth ? 0x2000 : 0)
        case .playStation: return 0x01 | 0x02 | 0x08 | motion | battery // Analog triggers, rumble, touchpad
        default: return 0x01 | 0x02 // Analog triggers and rumble
        }
    }

    func announce(_ output: any SteamControllerOutput, mask: UInt16) -> Bool {
        // Without the native relay bit (non-Steam profiles), Vibepollo converts native Steam
        // haptic commands to ordinary two-motor feedback.
        guard output.controllerArrival(index: index, activeMask: mask, type: family.rawValue,
                                       buttons: buttonMask, capabilities: capabilities) else { return false }
        announced = true
        // Arrival precedes metadata on the same reliable channel; replay what this link already read.
        if let attributes { sendAttributes(attributes, output) }
        if let battery { sendBattery(battery, output) }
        return true
    }

    func attributes(_ value: SteamControllerAttributes, output: any SteamControllerOutput) {
        attributes = value
        if announced { sendAttributes(value, output) }
    }
    private func sendAttributes(_ value: SteamControllerAttributes, _ output: any SteamControllerOutput) {
        if capabilities & 0x4000 != 0 { output.steamControllerAttributes(index: index, value) }
    }

    func battery(_ value: SteamControllerBattery, output: any SteamControllerOutput) {
        battery = value
        if announced { sendBattery(value, output) }
    }
    private func sendBattery(_ value: SteamControllerBattery, _ output: any SteamControllerOutput) {
        if capabilities & 0x40 != 0 { output.controllerBattery(index: index, state: value.state, percent: value.percent) }
    }

    func motion(_ samples: [MotionSample], output: any SteamControllerOutput) {
        guard announced, !paused, capabilities & 0x30 != 0 else { return }
        for sample in samples where !stoppedSensors.contains(sample.sensor) && output.controllerMotion(index: index, sensor: sample.sensor, x: sample.x, y: sample.y, z: sample.z) {
            if sample.sensor == .gyroscope { gyroMoving = sample != .zero(.gyroscope) }
        }
    }

    func update(_ report: SteamControllerReport, transport: any SteamControllerOutput, mask: UInt16) {
        guard !paused, !awaitingBaseline else { return }
        // A rejected terminal zero is retried with the next report rather than forgotten.
        if stoppedSensors.contains(.gyroscope), gyroMoving { stopGyro(output: transport) }
        let state = admission.admit(report.state)
        if previous != state {
            transport.controller(index: index, activeMask: mask, buttons: state.buttons.rawValue & buttonMask,
                leftTrigger: state.leftTrigger, rightTrigger: state.rightTrigger, leftX: state.leftX,
                leftY: state.leftY, rightX: state.rightX, rightY: state.rightY)
            previous = state
        }
        if family == .playStation || family == .steam {
            touch(report.leftPad, pad: 0, transport: transport)
            touch(report.rightPad, pad: 1, transport: transport)
        }
    }

    private func touch(_ contact: SteamControllerReport.Contact?, pad: Int, transport: any SteamControllerOutput) {
        if heldTouches[pad] {
            heldTouches[pad] = contact != nil
            return
        }
        guard contact != contacts[pad] else { return }
        let phase: UInt8 = contact == nil ? 2 : (contacts[pad] == nil ? 1 : 3)
        let x = contact?.x ?? 0
        if transport.controllerTouch(index: index, phase: phase, pad: family == .steam ? UInt8(pad) : 0,
            finger: family == .steam ? 0 : UInt32(pad), x: family == .steam ? x : (Float(pad) + x) / 2,
            y: contact?.y ?? 0, pressure: contact?.pressure ?? 0) {
            contacts[pad] = contact
        }
    }

    /// A host integrating angular rate must not keep the last nonzero sample.
    /// The host's rate request, applied on the main actor before the reader hears it.
    func motionRate(_ sensor: MotionSensor, hz: UInt16, output: any SteamControllerOutput) {
        if hz == 0 { stoppedSensors.insert(sensor) } else { stoppedSensors.remove(sensor) }
        if sensor == .gyroscope, hz == 0 { stopGyro(output: output) }
    }

    /// A gyro zero is still owed (the input queue rejected it).
    var owesGyroZero: Bool { gyroMoving }

    func stopGyro(output: any SteamControllerOutput) {
        if gyroMoving, output.controllerMotion(index: index, sensor: .gyroscope, x: 0, y: 0, z: 0) { gyroMoving = false }
    }

    func release(_ transport: any SteamControllerOutput, mask: UInt16) {
        stopGyro(output: transport)
        for pad in contacts.indices { touch(nil, pad: pad, transport: transport) }
        transport.controller(index: index, activeMask: mask, buttons: 0, leftTrigger: 0, rightTrigger: 0,
                             leftX: 0, leftY: 0, rightX: 0, rightY: 0)
    }
}

/// Attributes and battery that arrive before a native link's slot is announced. They are read
/// once per connection, so a failed arrival keeps them for the next attempt (R1 F3).
@MainActor struct SteamArrivalMetadata {
    var attributes: [UInt64: SteamControllerAttributes] = [:]
    var batteries: [UInt64: SteamControllerBattery] = [:]

    /// Gives the slot its pending metadata and announces it; consumed only on success.
    mutating func announce(_ slot: SteamControllerSlot, id: UInt64, output: any SteamControllerOutput, mask: UInt16) -> Bool {
        if let value = attributes[id] { slot.attributes(value, output: output) }
        if let value = batteries[id] { slot.battery(value, output: output) }
        guard slot.announce(output, mask: mask) else { return false }
        remove(id)
        return true
    }

    mutating func remove(_ id: UInt64) { attributes[id] = nil; batteries[id] = nil }
}
