import SwiftlightCore
import Testing
@testable import SwiftlightApp

@MainActor struct SteamControllerSlotTests {
    @Test(arguments: MacControllerProfile.allCases)
    func advertisesSelectedFamilyAndRoutesOnlySupportedControls(profile: MacControllerProfile) throws {
        let output = RecordedControllerOutput()
        let neutral = try sample()
        let bothPadsAndA = try sample(active: true)
        let slot = SteamControllerSlot(index: 2, profile: profile, initial: bothPadsAndA)
        #expect(slot.announce(output, mask: 5))
        let family = profile.family(for: .steam)
        #expect(output.type == family.rawValue && output.mask == 5 && output.index == 2)
        // Steam: 0x170b controls + 0x30 motion + 0x40 battery + 0x800 native haptics + 0x4000 attributes (USB link).
        #expect(output.capabilities == (family == .steam ? 0x5f7b : family == .playStation ? 0x7b : 3))
        slot.update(bothPadsAndA, transport: output, mask: 5)
        #expect(output.buttons == 0 && output.touches.isEmpty)
        slot.update(neutral, transport: output, mask: 5)
        slot.update(bothPadsAndA, transport: output, mask: 5)
        #expect(output.buttons == (family == .steam ? 0x00401000 : 0x1000))
        let hasPads = family == .steam || family == .playStation
        #expect(output.touches.count == (hasPads ? 2 : 0))
        if hasPads {
            #expect(output.touches.map(\.phase) == [1, 1])
            #expect(output.touches.map(\.pad) == (family == .steam ? [0, 1] : [0, 0]))
            #expect(output.touches.map(\.finger) == (family == .steam ? [0, 0] : [0, 1]))
            #expect(output.touches.map(\.x) == (family == .steam ? [0.5, 0.5] : [0.25, 0.75]))
            slot.update(bothPadsAndA, transport: output, mask: 5)
            #expect(output.touches.count == 2)
            slot.update(try sample(active: true, leftPadX: 0x40), transport: output, mask: 5)
            #expect(output.touches.map(\.phase) == [1, 1, 3])
        }
        slot.release(output, mask: 1)
        #expect(output.buttons == 0 && output.mask == 1)
        if hasPads { #expect(output.touches.suffix(2).map(\.phase) == [2, 2]) }
    }

    @Test func settingsRelayIsAdvertisedOnlyOnBluetoothLE() throws {
        let initial = try sample()
        for (link, expected) in [(SteamControllerAttributes.Transport.usb, UInt16(0x5f7b)), (.puck, 0x5f7b), (.bluetooth, 0x7f7b)] {
            #expect(SteamControllerSlot(index: 0, profile: .steam, initial: initial, transport: link).capabilities == expected)
        }
        #expect(SteamControllerSlot(index: 0, profile: .steam, initial: initial, offersMotion: false).capabilities & 0x30 == 0)
    }

    @Test func metadataWaitsForArrivalThenReplaysAndMotionZeroesGyroOnRelease() throws {
        let output = RecordedControllerOutput()
        let slot = SteamControllerSlot(index: 1, profile: .steam, initial: try sample(), transport: .puck)
        var attributes = SteamControllerAttributes(transport: .puck)
        attributes.firmwareBuildTime = 7
        slot.attributes(attributes, output: output)
        slot.battery(.init(state: .charging, percent: 40), output: output)
        slot.motion([.init(sensor: .gyroscope, x: 1, y: 2, z: 3)], output: output)
        #expect(output.log.isEmpty, "nothing before arrival")
        #expect(slot.announce(output, mask: 2))
        #expect(output.log == ["attributes 1 puck", "battery 1 3 40"])
        slot.motion([.init(sensor: .accelerometer, x: 0, y: 9.8, z: 0), .init(sensor: .gyroscope, x: 1, y: 2, z: 3)], output: output)
        #expect(output.log.suffix(2) == ["motion 1 1", "motion 1 2"])
        slot.release(output, mask: 0)
        #expect(output.log.last == "zero-gyro 1")
        let xbox = SteamControllerSlot(index: 0, profile: .xbox, initial: try sample())
        let other = RecordedControllerOutput()
        xbox.attributes(attributes, output: other); xbox.battery(.init(state: .full, percent: 100), output: other)
        #expect(xbox.announce(other, mask: 1))
        xbox.motion([.init(sensor: .gyroscope, x: 1, y: 0, z: 0)], output: other)
        #expect(other.log.isEmpty, "the Xbox profile advertises none of these")
    }

    @Test func gyroRateZeroSendsOneZeroSampleAndLeavesTheAccelerometerRunning() throws {
        let output = RecordedControllerOutput()
        let slot = SteamControllerSlot(index: 0, profile: .steam, initial: try sample())
        #expect(slot.announce(output, mask: 1))
        slot.stopGyro(output: output)
        #expect(output.log.isEmpty, "no zero sample for a gyro that never moved")
        slot.motion([.init(sensor: .gyroscope, x: 3, y: 0, z: 0)], output: output)
        slot.stopGyro(output: output)
        slot.stopGyro(output: output)
        #expect(output.log == ["motion 0 2", "zero-gyro 0"], "one zero sample, not repeated")
        slot.motion([.init(sensor: .accelerometer, x: 0, y: 9.8, z: 0)], output: output)
        #expect(output.log.last == "motion 0 1")
        slot.release(output, mask: 0)
        #expect(output.log.last == "motion 0 1", "release after a stopped gyro sends nothing more")
    }

    @Test func sticksTriggersAndPadContactsArriveCompleteAndStayInTheirOwnSlot() throws {
        let output = RecordedControllerOutput()
        let sticks = SteamControllerSlot(index: 0, profile: .steam, initial: try sample())
        let pads = SteamControllerSlot(index: 1, profile: .steam, initial: try sample())
        #expect(sticks.announce(output, mask: 1) && pads.announce(output, mask: 3))
        var raw = [UInt8](repeating: 0, count: 46)
        raw[0] = 0x45
        func put(_ value: Int16, _ offset: Int) {
            let bits = UInt16(bitPattern: value); raw[offset] = UInt8(bits & 0xff); raw[offset + 1] = UInt8(bits >> 8)
        }
        put(32767, 6); put(0, 8)            // triggers: left full, right released
        put(32767, 10); put(-32767, 12)     // left stick
        put(0, 14); put(32767, 16)          // right stick
        let moved = try #require(raw.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
        sticks.update(moved, transport: output, mask: 3)
        #expect(output.frames[0]?.last == .init(mask: 3, buttons: 0, lt: 255, rt: 0, lx: 32767, ly: -32767, rx: 0, ry: 32767))
        #expect(output.frames[1] == nil, "another slot's frames are untouched")

        var touch = [UInt8](repeating: 0, count: 46)
        touch[0] = 0x45
        touch[4] = 0x20; touch[5] = 0x02    // right and left pad touch bits
        func put2(_ value: Int16, _ offset: Int) {
            let bits = UInt16(bitPattern: value); touch[offset] = UInt8(bits & 0xff); touch[offset + 1] = UInt8(bits >> 8)
        }
        put2(16384, 18); put2(16384, 20); put2(16384, 22)   // left: x 0.75, y 0.25, pressure 0.5
        put2(-16384, 24); put2(-16384, 26); put2(8192, 28)  // right: x 0.25, y 0.75, pressure 0.25
        pads.update(try #require(touch.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))), transport: output, mask: 3)
        #expect(output.contacts == [
            .init(index: 1, phase: 1, pad: 0, finger: 0, x: 0.75, y: 0.25, pressure: 0.5),
            .init(index: 1, phase: 1, pad: 1, finger: 0, x: 0.25, y: 0.75, pressure: 0.25),
        ])
        #expect(output.frames[0]?.count == 1, "the pad slot's input does not reach the stick slot")
    }

    // R1 F1: a native sample the reader queued before it saw rate 0 arrives after the terminal
    // zero on the main actor; it is dropped, and the accelerometer keeps running.
    @Test func lateNativeGyroSampleAfterRateZeroCannotFollowTheZero() throws {
        let output = RecordedControllerOutput()
        let slot = SteamControllerSlot(index: 0, profile: .steam, initial: try sample())
        #expect(slot.announce(output, mask: 1))
        slot.motion([.init(sensor: .gyroscope, x: 3, y: 0, z: 0)], output: output)
        slot.motionRate(.gyroscope, hz: 0, output: output)
        #expect(output.log == ["motion 0 2", "zero-gyro 0"])
        slot.motion([.init(sensor: .accelerometer, x: 0, y: 9.8, z: 0), .init(sensor: .gyroscope, x: 4, y: 0, z: 0)], output: output)
        #expect(output.log == ["motion 0 2", "zero-gyro 0", "motion 0 1"], "the late gyro sample is dropped")
        slot.motionRate(.gyroscope, hz: 250, output: output)
        slot.motion([.init(sensor: .gyroscope, x: 5, y: 0, z: 0)], output: output)
        #expect(output.log.last == "motion 0 2", "a restarted gyro flows again")
    }

    // QA F8 (Swift side): a rejected terminal zero keeps its ownership and is retried.
    @Test func rejectedTerminalGyroZeroIsRetriedWithTheNextReport() throws {
        let output = RecordedControllerOutput()
        let slot = SteamControllerSlot(index: 0, profile: .steam, initial: try sample())
        #expect(slot.announce(output, mask: 1))
        slot.motion([.init(sensor: .gyroscope, x: 3, y: 0, z: 0)], output: output)
        output.motionAccepted = false
        slot.motionRate(.gyroscope, hz: 0, output: output)
        #expect(output.log.last == "rejected 0 2")
        output.motionAccepted = true
        slot.update(try sample(), transport: output, mask: 1)
        #expect(output.log.last == "zero-gyro 0")
        slot.update(try sample(), transport: output, mask: 1)
        #expect(output.log.filter { $0 == "zero-gyro 0" }.count == 1, "one zero, not one per report")
    }

    // R1 F3: a failed arrival does not consume the once-per-connection attributes and battery.
    @Test func failedArrivalKeepsMetadataForTheRetry() throws {
        let output = RecordedControllerOutput()
        var metadata = SteamArrivalMetadata()
        metadata.attributes[7] = SteamControllerAttributes(transport: .bluetooth)
        metadata.batteries[7] = .init(state: .discharging, percent: 60)
        output.arrivalAccepted = false
        let first = SteamControllerSlot(index: 0, profile: .steam, initial: try sample(), transport: .bluetooth)
        #expect(metadata.announce(first, id: 7, output: output, mask: 1) == false)
        #expect(output.log.isEmpty)
        output.arrivalAccepted = true
        let retry = SteamControllerSlot(index: 0, profile: .steam, initial: try sample(), transport: .bluetooth)
        #expect(metadata.announce(retry, id: 7, output: output, mask: 1) == true)
        #expect(output.log == ["attributes 0 bluetooth", "battery 0 2 60"])
        #expect(metadata.attributes.isEmpty && metadata.batteries.isEmpty)
    }

    // QA F6: unknown battery reaches the output as nil (0xFF on the wire), not 0.
    @Test func unknownBatteryPercentIsNotSentAsZero() throws {
        let output = RecordedControllerOutput()
        let slot = SteamControllerSlot(index: 0, profile: .steam, initial: try sample())
        #expect(slot.announce(output, mask: 1))
        slot.battery(GameControllerSensors.battery(level: 0, stateRawValue: -1), output: output)
        slot.battery(GameControllerSensors.battery(level: 0, stateRawValue: 0), output: output)
        #expect(output.log == ["battery 0 0 255", "battery 0 2 0"])
    }

    private func sample(active: Bool = false, leftPadX: UInt8 = 0) throws -> SteamControllerReport {
        var bytes = [UInt8](repeating: 0, count: 46)
        bytes[0] = 0x45
        if active {
            bytes[2] = 1
            bytes[4] = 0x20
            bytes[5] = 0x22
            bytes[19] = leftPadX
        }
        return try #require(bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
    }
}

private final class RecordedControllerOutput: SteamControllerOutput {
    var type: UInt8?, index: UInt8?, mask: UInt16?, capabilities: UInt16?, buttons: UInt32?
    var touches: [(phase: UInt8, pad: UInt8, finger: UInt32, x: Float)] = []
    /// Every frame and contact in full, per player index.
    struct Frame: Equatable { var mask: UInt16, buttons: UInt32, lt: UInt8, rt: UInt8, lx: Int16, ly: Int16, rx: Int16, ry: Int16 }
    struct Touch: Equatable { var index, phase, pad: UInt8; var finger: UInt32; var x, y, pressure: Float }
    var frames: [UInt8: [Frame]] = [:]
    var contacts: [Touch] = []
    func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> Bool {
        self.index = index
        self.mask = activeMask
        self.type = type
        self.capabilities = capabilities
        return arrivalAccepted
    }
    var arrivalAccepted = true
    var motionAccepted = true
    func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                    leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) {
        self.index = index
        self.mask = activeMask
        self.buttons = buttons
        frames[index, default: []].append(Frame(mask: activeMask, buttons: buttons, lt: leftTrigger, rt: rightTrigger,
                                                lx: leftX, ly: leftY, rx: rightX, ry: rightY))
    }
    func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> Bool {
        touches.append((phase, pad, finger, x))
        contacts.append(Touch(index: index, phase: phase, pad: pad, finger: finger, x: x, y: y, pressure: pressure))
        return true
    }
    var log: [String] = []
    func controllerMotion(index: UInt8, sensor: MotionSensor, x: Float, y: Float, z: Float) -> Bool {
        guard motionAccepted else { log.append("rejected \(index) \(sensor.rawValue)"); return false }
        log.append(x == 0 && y == 0 && z == 0 && sensor == .gyroscope ? "zero-gyro \(index)" : "motion \(index) \(sensor.rawValue)")
        return true
    }
    func controllerBattery(index: UInt8, state: ControllerBatteryState, percent: UInt8?) -> Bool {
        log.append("battery \(index) \(state.rawValue) \(percent ?? 255)"); return true
    }
    func steamControllerAttributes(index: UInt8, _ attributes: SteamControllerAttributes) -> Bool {
        log.append("attributes \(index) \(attributes.transport)"); return true
    }
}
