/// The parts of the DualSense HID protocol a native adapter needs for exact adaptive-trigger
/// output and touch contacts: pure framing and parsing, no device access.
///
/// Offsets are for the standard Sony extended state layout and count from the report ID
/// (a complete frame). Sources, cross-checked: SDL `src/joystick/hidapi/SDL_hidapi_ps5.c`
/// at 1ccdc55ff0fec29c2f34e1b9e85e13875127688f (effects struct 164-186, output framing
/// 1088-1112, touch records 1401-1417, report offsets 1608-1627) and the public ModdedZone
/// tester's readable source (output 296-317, touch 246-263), whose Bluetooth trigger output
/// is the one shown to work on this Mac.
public enum DualSenseHID {
    public enum Transport: Sendable, Equatable { case usb, bluetooth }

    /// Sony's vendor ID and the DualSense and DualSense Edge product IDs.
    public static let vendorID = 0x054c
    public static let productIDs = [0x0ce6, 0x0df2]

    // MARK: Adaptive trigger output

    /// One trigger's effect block exactly as the host relays it from the game: the mode byte
    /// and its ten parameters, written to the controller unchanged.
    public struct TriggerProgram: Sendable, Equatable {
        public let mode: UInt8
        public let parameters: [UInt8]

        /// Effect modes the firmware documents as trigger effects, which a host may relay:
        /// the legacy simple effects (0x01 continuous, 0x02 section, 0x06 vibration), their
        /// limited forms (0x11, 0x12), the factory effects (0x21 feedback, 0x22 bow,
        /// 0x23 galloping, 0x25 weapon, 0x26 vibration, 0x27 machine) and off (0x00, 0x05).
        /// Anything else, including the calibration modes 0xFC-0xFE, is never written.
        public static let effectModes: Set<UInt8> = [0x00, 0x01, 0x02, 0x05, 0x06, 0x11, 0x12,
                                                     0x21, 0x22, 0x23, 0x25, 0x26, 0x27]

        /// Nil for a block that is not ten parameters or whose mode is not an effect mode.
        public init?(mode: UInt8, parameters: [UInt8]) {
            guard parameters.count == 10, Self.effectModes.contains(mode) else { return nil }
            self.mode = mode
            self.parameters = parameters
        }

        /// The off effect public implementations send (mode 0x05, all parameters zero).
        public static let off = TriggerProgram(mode: 0x05, parameters: Array(repeating: 0, count: 10))!

        /// Whether the effect leaves the trigger free.
        public var isOff: Bool { mode == 0x00 || mode == 0x05 }

        var bytes: [UInt8] { [mode] + parameters }

        /// The controller's own factory block for a typed effect, the inverse of
        /// `AdaptiveTriggerEffect.dualSense(type:payload:)`: off (0x05), feedback (0x21),
        /// weapon (0x25) and vibration (0x26). The block holds no finer value than its fields:
        /// each nonzero strength or amplitude becomes the nearest of its eight levels (at least
        /// the first), a position the nearest of its ten zones and a frequency the nearest byte.
        /// A weapon of strength 0 is off, as Apple's weapon effect defines it. Nil for a value
        /// outside 0...1, a zone count other than ten, or a weapon whose zones the block cannot
        /// hold (start 2...7, end after it and at most 8).
        public init?(_ effect: AdaptiveTriggerEffect) {
            let unit: (Float) -> Bool = { $0.isFinite && (0...1).contains($0) }
            func level(_ value: Float) -> UInt32 { max(1, min(8, UInt32((value * 8).rounded()))) }
            func zones(_ values: [Float]) -> [UInt8]? {
                guard values.count == AdaptiveTriggerEffect.zoneCount, values.allSatisfy(unit) else { return nil }
                var mask: UInt16 = 0, field: UInt32 = 0
                for (zone, value) in values.enumerated() where value > 0 {
                    mask |= 1 << zone
                    field |= (level(value) - 1) << (3 * UInt32(zone))
                }
                return [UInt8(mask & 0xff), UInt8(mask >> 8),
                        UInt8(field & 0xff), UInt8(field >> 8 & 0xff), UInt8(field >> 16 & 0xff), UInt8(field >> 24),
                        0, 0, 0, 0]
            }
            switch effect {
            case .off:
                self = .off
            case .feedback(let strengths):
                guard let parameters = zones(strengths) else { return nil }
                self.init(mode: 0x21, parameters: parameters)
            case .vibration(let amplitudes, let frequency):
                guard unit(frequency), var parameters = zones(amplitudes) else { return nil }
                parameters[8] = UInt8((frequency * 255).rounded())
                self.init(mode: 0x26, parameters: parameters)
            case .weapon(let start, let end, let strength):
                guard unit(start), unit(end), unit(strength) else { return nil }
                if strength == 0 { self = .off; return }
                let first = Int((start * 9).rounded()), last = Int((end * 9).rounded())
                guard (2...7).contains(first), first < last, last <= 8 else { return nil }
                let mask = UInt16(1) << first | UInt16(1) << last
                self.init(mode: 0x25, parameters: [UInt8(mask & 0xff), UInt8(mask >> 8), UInt8(level(strength) - 1),
                                                   0, 0, 0, 0, 0, 0, 0])
            }
        }
    }

    /// Length of the shared effects payload in both transports' output reports.
    static let effectsLength = 47
    /// Validity bits in the effects payload's first byte: right trigger, left trigger.
    static let rightTriggerValid: UInt8 = 0x04
    static let leftTriggerValid: UInt8 = 0x08

    /// The effects payload that changes only the given triggers: their validity bits are the
    /// only ones set, so rumble, audio, lights and the other trigger are left as they are.
    static func triggerEffects(left: TriggerProgram?, right: TriggerProgram?) -> [UInt8] {
        var effects = [UInt8](repeating: 0, count: effectsLength)
        if let right { effects[0] |= rightTriggerValid; effects.replaceSubrange(10..<21, with: right.bytes) }
        if let left { effects[0] |= leftTriggerValid; effects.replaceSubrange(21..<32, with: left.bytes) }
        return effects
    }

    /// The complete output report (report ID first) that sets only the given triggers, or nil
    /// when neither is given. USB: 48 bytes, ID 0x02 then the effects payload. Bluetooth: 78
    /// bytes, ID 0x31, the sequence in the high nibble of byte 1, tag 0x10, the effects payload
    /// from byte 3, zero padding, and the CRC-32 of 0xA2 followed by bytes 0...73, little-endian
    /// in bytes 74...77. `sequence` uses its low four bits.
    public static func triggerOutputReport(_ transport: Transport, sequence: UInt8,
                                           left: TriggerProgram?, right: TriggerProgram?) -> [UInt8]? {
        guard left != nil || right != nil else { return nil }
        let effects = triggerEffects(left: left, right: right)
        switch transport {
        case .usb:
            return [0x02] + effects
        case .bluetooth:
            var report = [UInt8](repeating: 0, count: 78)
            report[0] = 0x31
            report[1] = (sequence & 0x0f) << 4
            report[2] = 0x10
            report.replaceSubrange(3..<(3 + effectsLength), with: effects)
            let crc = crc32(prefix: 0xa2, report[0..<74])
            for i in 0..<4 { report[74 + i] = UInt8(truncatingIfNeeded: crc >> (8 * UInt32(i))) }
            return report
        }
    }

    /// Reflected IEEE CRC-32 (polynomial 0xEDB88320, initial and final XOR 0xFFFFFFFF) over one
    /// prefix byte followed by `bytes`, as DualSense Bluetooth reports carry it.
    public static func crc32<C: Collection>(prefix: UInt8, _ bytes: C) -> UInt32 where C.Element == UInt8 {
        var crc: UInt32 = 0xffff_ffff
        func add(_ byte: UInt8) {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
        }
        add(prefix)
        for byte in bytes { add(byte) }
        return ~crc
    }

    // MARK: Touch input

    /// One of the touchpad's two contact records. Presence is the record's own flag: an
    /// absent record can keep its last coordinates, and a present one can be at (0, 0).
    public struct TouchRecord: Sendable, Equatable {
        public var present: Bool
        /// The controller's seven-bit tracking ID; it changes when a new finger takes the record.
        public var trackingID: UInt8
        /// Twelve-bit coordinates.
        public var x: UInt16
        public var y: UInt16

        public init(present: Bool, trackingID: UInt8, x: UInt16, y: UInt16) {
            self.present = present; self.trackingID = trackingID; self.x = x; self.y = y
        }

        /// Decodes a four-byte record `[c, a, b, d]`.
        init(_ c: UInt8, _ a: UInt8, _ b: UInt8, _ d: UInt8) {
            present = c & 0x80 == 0
            trackingID = c & 0x7f
            x = UInt16(a) | UInt16(b & 0x0f) << 8
            y = UInt16(b >> 4) | UInt16(d) << 4
        }
    }

    /// Where the common state begins in a complete input frame, or nil for a frame that does
    /// not carry the extended state: USB report 0x01 of at least 64 bytes, or Bluetooth report
    /// 0x31 of 78 bytes whose CRC (0xA1 followed by bytes 0...73) matches. Bluetooth's simple
    /// report 0x01 (10 or 78 bytes, as SDL classifies it at the revision above) carries no
    /// touch data; it says nothing about the fingers.
    static func stateOffset(_ frame: [UInt8]) -> Int? {
        guard let id = frame.first else { return nil }
        switch id {
        case 0x01 where frame.count >= 64 && frame.count != 78:
            return 1
        case 0x31 where frame.count == 78:
            let crc = crc32(prefix: 0xa1, frame[0..<74])
            let carried = (0..<4).reduce(UInt32(0)) { $0 | UInt32(frame[74 + $1]) << (8 * UInt32($1)) }
            return crc == carried ? 2 : nil
        default:
            return nil
        }
    }

    /// A complete frame (report ID first) from an input callback's report ID and buffer, which
    /// may or may not begin with the ID: the known complete lengths (64 for USB 0x01 and 78 for
    /// Bluetooth's simple 0x01; 78 for Bluetooth 0x31) decide, so a payload byte equal to the ID
    /// is never mistaken for it.
    public static func frame(reportID: UInt32, _ bytes: [UInt8]) -> [UInt8] {
        let id = UInt8(truncatingIfNeeded: reportID)
        let complete: Set<Int> = id == 0x31 ? [78] : id == 0x01 ? [64, 78] : []
        if complete.contains(bytes.count + 1) { return [id] + bytes }
        if bytes.first == id { return bytes }
        return [id] + bytes
    }

    /// The two contact records of an extended input frame (report ID first), or nil for any
    /// other frame.
    public static func touchRecords(_ frame: [UInt8]) -> [TouchRecord]? {
        guard let p = stateOffset(frame) else { return nil }
        return [32, 36].map { o in TouchRecord(frame[p + o], frame[p + o + 1], frame[p + o + 2], frame[p + o + 3]) }
    }

    /// Whether the physical touchpad click is down in an extended input frame, or nil for any
    /// other frame. Independent of the contact records.
    public static func touchpadClick(_ frame: [UInt8]) -> Bool? {
        guard let p = stateOffset(frame) else { return nil }
        return frame[p + 9] & 0x02 != 0
    }

    /// A raw coordinate on the wire's 0...1 scale. The host's virtual DualSense maps 0...1 to
    /// 0...1919 and 0...1079, so dividing by those extents carries a raw value to the same raw
    /// value on the host's pad. Larger values are clamped to 1.
    public static func normalized(x: UInt16, y: UInt16) -> TouchContact {
        TouchContact(x: min(1, Float(x) / 1919), y: min(1, Float(y) / 1079))
    }
}

/// Turns successive touch records into the contacts a host should hold, finger 0 for the first
/// record and finger 1 for the second. When a record's tracking ID changes while it stays
/// present, a different finger has replaced the first between two reports: the first one is
/// ended before the new one begins, so the host never draws a line between them.
public struct DualSenseTouchTracker: Sendable, Equatable {
    private var ids: [UInt32: UInt8] = [:]

    public init() {}

    /// The snapshots to deliver in order: one, or two when a finger was replaced.
    public mutating func update(_ records: [DualSenseHID.TouchRecord]) -> [TouchContacts] {
        var contacts: TouchContacts = [:]
        var replaced: Set<UInt32> = []
        var next: [UInt32: UInt8] = [:]
        for (index, record) in records.prefix(2).enumerated() where record.present {
            let finger = UInt32(index)
            if let previous = ids[finger], previous != record.trackingID { replaced.insert(finger) }
            next[finger] = record.trackingID
            contacts[finger] = DualSenseHID.normalized(x: record.x, y: record.y)
        }
        ids = next
        guard !replaced.isEmpty else { return [contacts] }
        return [contacts.filter { !replaced.contains($0.key) }, contacts]
    }
}
