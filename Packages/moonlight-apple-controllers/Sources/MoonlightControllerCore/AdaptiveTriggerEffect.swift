/// A resistance effect for one adaptive trigger, in the terms public controller APIs offer
/// (Apple's `GCDualSenseAdaptiveTrigger`). Strengths, amplitudes and frequency are 0...1;
/// positions are 0...1 along the trigger's travel.
public enum AdaptiveTriggerEffect: Sendable, Equatable {
    public static let zoneCount = 10

    /// No resistance.
    case off
    /// Constant resistance in each of the ten zones along the travel (0 is none).
    case feedback(strengths: [Float])
    /// Resistance from `start` until the trigger passes `end`, then a release.
    case weapon(start: Float, end: Float, strength: Float)
    /// The trigger arm strikes back in each zone at its amplitude (0 is none), at `frequency`.
    case vibration(amplitudes: [Float], frequency: Float)

    /// What a DualSense trigger effect block (an effect type byte and its 10-byte payload, as a
    /// host relays it from the game) means here.
    public enum DualSenseDecoding: Sendable, Equatable {
        case effect(AdaptiveTriggerEffect)
        /// A valid DualSense effect with no equivalent here (for example bow, galloping or
        /// machine, the simple weapon and vibration variants, or the limited variants). It is
        /// not approximated.
        case unsupported(type: UInt8)
        /// The block is not a well-formed effect of its type.
        case malformed
    }

    /// Decodes a DualSense trigger effect block. The documented factory effects are decoded:
    /// off (0x05), feedback (0x21), weapon (0x25) and vibration (0x26). Their layout
    /// follows the community description common-c cites, Nielk1's TriggerEffectGenerator
    /// (MIT; gist 6d54cc2c00d2201ccb8c2720ad7538db, checked at revision
    /// f73a299fdc52f43be84d39e62734192ad82bb393: `MultiplePositionFeedback`, `Weapon`,
    /// `MultiplePositionVibration`):
    ///
    /// - feedback and vibration: payload bytes 0-1 are a little-endian mask of the active
    ///   zones (bit i = zone i, zones 0...9); bytes 2-5 are a little-endian field of 3-bit
    ///   values, zone i in bits 3i...3i+2, each holding the zone's level minus one (levels
    ///   1...8). Vibration's frequency is byte 8.
    /// - weapon: bytes 0-1 are a mask with exactly two bits, the start zone (2...7) and the end
    ///   zone (after the start, at most 8); byte 2 holds the strength minus one (bits 0-2).
    ///
    /// Zone z is position z / 9, level l is strength l / 8, and frequency byte f is f / 255.
    /// Type 0x00, which carries no effect, is read as off.
    ///
    /// Of the firmware's older simple effects, only simple feedback (0x01, continuous
    /// resistance) is decoded, because its two parameters read the same in every independent
    /// description: byte 0 is the start position along the travel and byte 1 the force, both
    /// 0...255, and the remaining bytes are unused (SDL's `test/testcontroller.c` sends
    /// `01 00 6E` as "constant resistance across entire trigger pull"; DualSense-Windows
    /// `DS5State.h` `ContinuousResitance` {startPosition, force}; pydualsense `Rigid`; Nielk1
    /// `Simple_Feedback(position, strength)`). It is the feedback effect from the start zone,
    /// round(position × 9 / 255), to the end of travel at force / 255: the block Apple's
    /// `setModeFeedback(startPosition:resistiveStrength:)` produces, by Nielk1's capture-log
    /// Apple factories. Simple weapon (0x02) is not decoded: those sources disagree on whether
    /// byte 2 is a force (Nielk1) or unused (DualSense-Windows `SectionResitance`, pydualsense
    /// `Pulse`), and Apple's weapon effect needs a strength that a block with no force, or a
    /// force of 0, does not give.
    public static func dualSense(type: UInt8, payload: [UInt8]) -> DualSenseDecoding {
        guard payload.count == 10 else { return .malformed }
        let mask = UInt16(payload[0]) | UInt16(payload[1]) << 8
        switch type {
        case 0x00, 0x05:
            return .effect(.off)
        case 0x01:
            // Integer rounding: position × 9 / 255 is never exactly half a zone for a byte.
            let startZone = (Int(payload[0]) * 9 + 127) / 255, strength = Float(payload[1]) / 255
            return .effect(.feedback(strengths: (0..<zoneCount).map { $0 >= startZone ? strength : 0 }))
        case 0x21:
            guard let levels = zoneLevels(mask: mask, payload) else { return .malformed }
            return .effect(.feedback(strengths: levels))
        case 0x26:
            guard let levels = zoneLevels(mask: mask, payload) else { return .malformed }
            return .effect(.vibration(amplitudes: levels, frequency: Float(payload[8]) / 255))
        case 0x25:
            guard mask.nonzeroBitCount == 2 else { return .malformed }
            let start = mask.trailingZeroBitCount, end = 15 - mask.leadingZeroBitCount
            guard (2...7).contains(start), end <= 8 else { return .malformed }
            return .effect(.weapon(start: Float(start) / 9, end: Float(end) / 9, strength: Float(payload[2] & 0x07 + 1) / 8))
        case 0x02, 0x06, 0x11, 0x12, 0x22, 0x23, 0x27, 0xFC, 0xFD, 0xFE:
            return .unsupported(type: type)
        default:
            return .malformed
        }
    }

    private static func zoneLevels(mask: UInt16, _ payload: [UInt8]) -> [Float]? {
        guard mask >> zoneCount == 0 else { return nil }
        let field = UInt32(payload[2]) | UInt32(payload[3]) << 8 | UInt32(payload[4]) << 16 | UInt32(payload[5]) << 24
        return (0..<zoneCount).map { zone in
            mask & (1 << zone) == 0 ? 0 : Float((field >> (3 * UInt32(zone))) & 0x07 + 1) / 8
        }
    }
}
