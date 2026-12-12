#if os(macOS)
import SwiftlightCore
import SwiftlightTransport

protocol SteamControllerOutput {
    func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> Bool
    func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                    leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16)
    func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> Bool
}

extension StreamTransport: SteamControllerOutput {}

/// Per-player contact IDs and input admission live for one capture. A PlayStation profile
/// presents the two physical pads as the two halves of a single virtual touchpad.
@MainActor final class SteamControllerSlot {
    let index: UInt8
    private let family: ControllerFamily
    private var admission: ControllerInputState.Admission
    private var previous: ControllerInputState?
    private var contacts = [SteamControllerReport.Contact?](repeating: nil, count: 2)
    private var heldTouches: [Bool]

    init(index: UInt8, profile: MacControllerProfile, initial: SteamControllerReport) {
        self.index = index
        family = profile.family(for: .steam)
        admission = .init(held: initial.state)
        heldTouches = [initial.leftPad != nil, initial.rightPad != nil]
    }

    private var buttonMask: UInt32 {
        switch family {
        case .steam: SteamControllerReport.supportedButtons
        case .playStation: SteamControllerReport.supportedButtons & 0x0030ffff
        default: SteamControllerReport.supportedButtons & 0x002fffff
        }
    }

    func announce(_ transport: any SteamControllerOutput, mask: UInt16) -> Bool {
        // All profiles receive ordinary two-motor feedback. Vibepollo converts native
        // Steam haptic commands to that same feedback when its raw relay bit is clear.
        let capabilities: UInt16 = switch family {
        case .steam: SteamControllerReport.steamCapabilities
        case .playStation: 0x01 | 0x02 | 0x08 // Analog triggers, rumble, touchpad
        default: 0x01 | 0x02 // Analog triggers and rumble
        }
        return transport.controllerArrival(index: index, activeMask: mask, type: family.rawValue,
                                          buttons: buttonMask, capabilities: capabilities)
    }

    func update(_ report: SteamControllerReport, transport: any SteamControllerOutput, mask: UInt16) {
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

    func release(_ transport: any SteamControllerOutput, mask: UInt16) {
        for pad in contacts.indices { touch(nil, pad: pad, transport: transport) }
        transport.controller(index: index, activeMask: mask, buttons: 0, leftTrigger: 0, rightTrigger: 0,
                             leftX: 0, leftY: 0, rightX: 0, rightY: 0)
    }
}
#endif
