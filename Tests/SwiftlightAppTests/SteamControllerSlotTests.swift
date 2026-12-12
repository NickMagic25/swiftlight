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
        #expect(output.capabilities == (family == .steam ? 0x170b : family == .playStation ? 11 : 3))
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
    func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> Bool {
        self.index = index
        self.mask = activeMask
        self.type = type
        self.capabilities = capabilities
        return true
    }
    func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                    leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) {
        self.index = index
        self.mask = activeMask
        self.buttons = buttons
    }
    func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> Bool {
        touches.append((phase, pad, finger, x))
        return true
    }
}
