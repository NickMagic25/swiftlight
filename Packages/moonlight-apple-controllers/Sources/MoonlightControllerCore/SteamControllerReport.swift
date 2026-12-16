// SPDX-License-Identifier: GPL-3.0-or-later
// Valve 2026 report layout and mapping adapted from Nonary/moonlight-qt, revision
// 41784d6c09c79f0cf03aea57dcb3a7262916f47e, app/streaming/input/steamcontroller/.
import Foundation

public struct SteamControllerReport: Sendable, Equatable {
    public struct Contact: Sendable, Equatable {
        public let x, y, pressure: Float
    }
    public let state: ControllerInputState
    public let leftPad, rightPad: Contact?

    // Indices are Valve button bits. Values are the GameStream supported-button bits.
    private static let buttonMap: [UInt32] = [
        // A, B, X, Y, quick access, right stick click, menu, right upper grip.
        0x1000, 0x2000, 0x4000, 0x8000, 0x200000, 0x80, 0x10, 0x010000,
        // Right lower grip, RB, D-pad down/right/left/up, view, left stick click.
        0x040000, 0x200, 2, 8, 4, 1, 0x20, 0x40,
        // Guide, left upper/lower grips, LB, right stick touch, pad contact/click, RT click.
        0x400, 0x020000, 0x080000, 0x100, 0x02000000, 0, 0x08100000, 0x20000000,
        // Left stick touch, pad contact/click, LT click, right/left grip sense.
        0x01000000, 0, 0x04100000, 0x10000000, 0x00800000, 0x00400000
    ]
    public static let supportedButtons = buttonMap.reduce(0, |)
    // Analog triggers, standard rumble, touchpad, dual touchpads, grip/stick touch and authoritative clicks.
    public static let steamCapabilities: UInt16 = 0x0001 | 0x0002 | 0x0008 | 0x0100 | 0x0200 | 0x0400 | 0x1000

    public init?(bytes: UnsafeBufferPointer<UInt8>) {
        guard let id = bytes.first else { return nil }
        switch id {
        case 0x42: guard bytes.count >= 54 else { return nil }
        case 0x45, 0x47: guard bytes.count >= 46 else { return nil }
        default: return nil
        }
        func word(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        }
        func signed(_ offset: Int) -> Float { Float(Int16(bitPattern: word(offset))) }
        let bits = UInt32(word(2)) | UInt32(word(4)) << 16
        var flags: UInt32 = 0
        for (bit, mask) in Self.buttonMap.enumerated() where bits & (1 << bit) != 0 { flags |= mask }
        func trigger(_ offset: Int) -> Float {
            let value = signed(offset) / 32767
            return value > 0.13 ? value : 0
        }
        // GameController supplies a neutral dead zone; raw HID sticks can jitter around
        // their centre. A reproducible neutral sample also releases held-on-connect admission.
        func stick(_ offset: Int) -> (Float, Float) {
            let x = signed(offset) / 32767, y = signed(offset + 2) / 32767
            return x * x + y * y < 0.04 * 0.04 ? (0, 0) : (x, y)
        }
        let left = stick(10), right = stick(14)
        state = ControllerInputState(buttons: .init(rawValue: flags),
            leftTrigger: trigger(6), rightTrigger: trigger(8),
            leftX: left.0, leftY: left.1, rightX: right.0, rightY: right.1)
        func contact(_ bit: Int, _ offset: Int) -> Contact? {
            guard bits & (1 << bit) != 0 else { return nil }
            let start = offset + (id == 0x47 ? 2 : 0)
            return Contact(x: signed(start) / 65536 + 0.5, y: min(1, 0.5 - signed(start + 2) / 65536),
                           pressure: min(1, Float(word(start + 4)) / 32768))
        }
        leftPad = contact(25, 18)
        rightPad = contact(21, 24)
    }
}
