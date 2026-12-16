import Testing
@testable import MoonlightControllerCore

/// Literal oracles for the DualSense framing and touch records. Each expected byte is written
/// out here from the sources the protocol cites, not computed by the code under test. Nothing
/// here touches a device.
struct DualSenseHIDProtocolTests {
    typealias Program = DualSenseHID.TriggerProgram

    /// The public tester's blocks (mode, then ten parameters).
    static let click = Program(mode: 0x02, parameters: [0x50, 0xA0, 0, 0, 0, 0, 0, 0, 0, 0])!
    static let stiff = Program(mode: 0x01, parameters: [0x00, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0])!
    static let buzz = Program(mode: 0x26, parameters: [0xFF, 0x03, 0xFF, 0xFF, 0xFF, 0x3F, 0x00, 0x00, 0x28, 0x00])!

    // MARK: CRC

    /// The standard check value of reflected CRC-32: "123456789" gives 0xCBF43926.
    @Test func crcMatchesTheStandardCheckValue() {
        #expect(DualSenseHID.crc32(prefix: 0x31, Array("23456789".utf8)) == 0xCBF4_3926)
    }

    // MARK: Trigger programs

    @Test func onlyTenParameterEffectModesAreRelayed() {
        #expect(Program(mode: 0x02, parameters: [0x50, 0xA0, 0, 0, 0, 0, 0, 0, 0]) == nil, "nine parameters")
        for calibration: UInt8 in [0xFC, 0xFD, 0xFE] {
            #expect(Program(mode: calibration, parameters: Array(repeating: 0, count: 10)) == nil)
        }
        #expect(Program(mode: 0x03, parameters: Array(repeating: 0, count: 10)) == nil)
        #expect(Program.off.mode == 0x05 && Program.off.parameters == Array(repeating: 0, count: 10))
        #expect(Program(mode: 0x00, parameters: Array(repeating: 0, count: 10))?.isOff == true)
        #expect(!Self.click.isOff)
    }

    // MARK: USB output

    @Test func usbClickOnBothTriggersSetsOnlyTheTriggerFields() throws {
        let report = try #require(DualSenseHID.triggerOutputReport(.usb, sequence: 9, left: Self.click, right: Self.click))
        var expected = [UInt8](repeating: 0, count: 48)
        expected[0] = 0x02
        expected[1] = 0x0C
        // Right block at 11...21, left at 22...32.
        expected[11] = 0x02; expected[12] = 0x50; expected[13] = 0xA0
        expected[22] = 0x02; expected[23] = 0x50; expected[24] = 0xA0
        #expect(report == expected)
    }

    @Test func oneTriggerLeavesTheOtherAndEverythingElseUnrequested() throws {
        let right = try #require(DualSenseHID.triggerOutputReport(.usb, sequence: 0, left: nil, right: Self.stiff))
        #expect(right[1] == 0x04)
        #expect(Array(right[11...21]) == [0x01, 0x00, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0])
        #expect(right[2...10].allSatisfy { $0 == 0 } && right[22...].allSatisfy { $0 == 0 }, "nothing else is requested")
        let left = try #require(DualSenseHID.triggerOutputReport(.usb, sequence: 0, left: .off, right: nil))
        #expect(left[1] == 0x08)
        #expect(Array(left[22...32]) == [0x05, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        #expect(DualSenseHID.triggerOutputReport(.usb, sequence: 0, left: nil, right: nil) == nil)
    }

    // MARK: Bluetooth output

    @Test func bluetoothBuzzIsFramedWithSequenceTagAndCRC() throws {
        let report = try #require(DualSenseHID.triggerOutputReport(.bluetooth, sequence: 0x13, left: Self.buzz, right: Self.buzz))
        #expect(report.count == 78)
        #expect(Array(report[0...3]) == [0x31, 0x30, 0x10, 0x0C], "ID, sequence 3 in the high nibble, tag, validity")
        let buzz: [UInt8] = [0x26, 0xFF, 0x03, 0xFF, 0xFF, 0xFF, 0x3F, 0x00, 0x00, 0x28, 0x00]
        #expect(Array(report[13...23]) == buzz, "right")
        #expect(Array(report[24...34]) == buzz, "left")
        #expect(report[4...12].allSatisfy { $0 == 0 })
        #expect(report[35...73].allSatisfy { $0 == 0 }, "no rumble, audio, light or padding request")
        let crc = DualSenseHID.crc32(prefix: 0xA2, report[0...73])
        #expect(Array(report[74...77]) == [UInt8(crc & 0xFF), UInt8(crc >> 8 & 0xFF), UInt8(crc >> 16 & 0xFF), UInt8(crc >> 24)])
    }

    /// The CRC covers the whole frame: changing one effect byte changes it.
    @Test func bluetoothCRCDependsOnTheEffect() throws {
        let click = try #require(DualSenseHID.triggerOutputReport(.bluetooth, sequence: 0, left: nil, right: Self.click))
        let stiff = try #require(DualSenseHID.triggerOutputReport(.bluetooth, sequence: 0, left: nil, right: Self.stiff))
        #expect(click[74...77] != stiff[74...77])
        #expect(click[3] == 0x04)
    }

    // MARK: Touch input

    /// A USB extended frame (report 0x01, 64 bytes) with the given contact records and click.
    static func usbFrame(_ first: [UInt8], _ second: [UInt8], click: Bool = false) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: 64)
        frame[0] = 0x01
        frame[10] = click ? 0x02 : 0
        frame.replaceSubrange(33...36, with: first)
        frame.replaceSubrange(37...40, with: second)
        return frame
    }

    /// A Bluetooth extended frame (report 0x31, 78 bytes, CRC over 0xA1 and bytes 0...73).
    static func bluetoothFrame(_ first: [UInt8], _ second: [UInt8], click: Bool = false, corruptCRC: Bool = false) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: 78)
        frame[0] = 0x31
        frame[11] = click ? 0x02 : 0
        frame.replaceSubrange(34...37, with: first)
        frame.replaceSubrange(38...41, with: second)
        let crc = DualSenseHID.crc32(prefix: 0xA1, frame[0...73]) ^ (corruptCRC ? 1 : 0)
        for i in 0..<4 { frame[74 + i] = UInt8(truncatingIfNeeded: crc >> (8 * UInt32(i))) }
        return frame
    }

    @Test func usbRecordsDecodePresenceIDAndCoordinates() throws {
        let records = try #require(DualSenseHID.touchRecords(Self.usbFrame([0x05, 0x23, 0x61, 0x45], [0x85, 0x23, 0x61, 0x45])))
        #expect(records == [.init(present: true, trackingID: 5, x: 0x123, y: 0x456),
                            .init(present: false, trackingID: 5, x: 0x123, y: 0x456)])
        let origin = try #require(DualSenseHID.touchRecords(Self.usbFrame([0, 0, 0, 0], [0x80, 0, 0, 0])))
        #expect(origin[0] == .init(present: true, trackingID: 0, x: 0, y: 0), "a contact at the origin is a contact")
        #expect(!origin[1].present)
    }

    @Test func bluetoothRecordsNeedAValidCRCAndTheirOwnOffsets() throws {
        let records = try #require(DualSenseHID.touchRecords(Self.bluetoothFrame([0x05, 0x23, 0x61, 0x45], [0x80, 0, 0, 0])))
        #expect(records[0] == .init(present: true, trackingID: 5, x: 0x123, y: 0x456))
        #expect(DualSenseHID.touchRecords(Self.bluetoothFrame([0x05, 0x23, 0x61, 0x45], [0x80, 0, 0, 0], corruptCRC: true)) == nil)
    }

    @Test func aSimpleReportCarriesNoTouchInformation() {
        #expect(DualSenseHID.touchRecords([0x01] + [UInt8](repeating: 0, count: 9)) == nil)
        #expect(DualSenseHID.touchpadClick([0x01] + [UInt8](repeating: 0, count: 9)) == nil)
        #expect(DualSenseHID.touchRecords([0x02] + [UInt8](repeating: 0, count: 63)) == nil)
    }

    @Test func theClickIsReadApartFromTheContacts() {
        #expect(DualSenseHID.touchpadClick(Self.usbFrame([0x80, 0, 0, 0], [0x80, 0, 0, 0], click: true)) == true)
        #expect(DualSenseHID.touchpadClick(Self.usbFrame([0x05, 1, 2, 3], [0x80, 0, 0, 0])) == false)
        #expect(DualSenseHID.touchpadClick(Self.bluetoothFrame([0x80, 0, 0, 0], [0x80, 0, 0, 0], click: true)) == true)
    }

    @Test func callbackBuffersBecomeCompleteFramesWhetherOrNotTheyCarryTheID() {
        let usb = Self.usbFrame([0x05, 0x23, 0x61, 0x45], [0x80, 0, 0, 0])
        #expect(DualSenseHID.frame(reportID: 0x01, usb) == usb)
        #expect(DualSenseHID.frame(reportID: 0x01, Array(usb.dropFirst())) == usb)
        var payloadStartingWithID = Array(usb.dropFirst()); payloadStartingWithID[0] = 0x01
        #expect(DualSenseHID.frame(reportID: 0x01, payloadStartingWithID).count == 64, "a payload byte equal to the ID is not the ID")
        let bluetooth = Self.bluetoothFrame([0x05, 0x23, 0x61, 0x45], [0x80, 0, 0, 0])
        #expect(DualSenseHID.frame(reportID: 0x31, bluetooth) == bluetooth)
        #expect(DualSenseHID.frame(reportID: 0x31, Array(bluetooth.dropFirst())) == bluetooth)
    }

    @Test func coordinatesNormalizeOntoTheHostsPadExtents() {
        #expect(DualSenseHID.normalized(x: 0, y: 0) == TouchContact(x: 0, y: 0))
        #expect(DualSenseHID.normalized(x: 1919, y: 1079) == TouchContact(x: 1, y: 1))
        #expect(DualSenseHID.normalized(x: 4095, y: 4095) == TouchContact(x: 1, y: 1), "clamped")
    }

    // MARK: Tracker

    @Test func trackedContactsBeginMoveAndLiftOnTheirOwnRecord() {
        var tracker = DualSenseTouchTracker()
        let down = DualSenseHID.TouchRecord(present: true, trackingID: 7, x: 0, y: 1079)
        let up = DualSenseHID.TouchRecord(present: false, trackingID: 7, x: 0, y: 1079)
        let second = DualSenseHID.TouchRecord(present: true, trackingID: 8, x: 1919, y: 0)
        #expect(tracker.update([down, up]) == [[0: TouchContact(x: 0, y: 1)]])
        #expect(tracker.update([down, second]) == [[0: TouchContact(x: 0, y: 1), 1: TouchContact(x: 1, y: 0)]])
        #expect(tracker.update([up, second]) == [[1: TouchContact(x: 1, y: 0)]], "a lift keeps its last coordinates but is not a contact")
        #expect(tracker.update([up, up]) == [[:]])
    }

    /// A new finger in a record between two reports ends the old one first, so the host never
    /// joins them with a move.
    @Test func aReplacedFingerEndsBeforeTheNewOneBegins() {
        var tracker = DualSenseTouchTracker()
        let old = DualSenseHID.TouchRecord(present: true, trackingID: 126, x: 100, y: 100)
        let new = DualSenseHID.TouchRecord(present: true, trackingID: 127, x: 1000, y: 500)
        let none = DualSenseHID.TouchRecord(present: false, trackingID: 0, x: 0, y: 0)
        _ = tracker.update([old, none])
        let snapshots = tracker.update([new, none])
        #expect(snapshots.count == 2)
        #expect(snapshots[0].isEmpty)
        #expect(snapshots[1][0] == DualSenseHID.normalized(x: 1000, y: 500))
        let wrapped = DualSenseHID.TouchRecord(present: true, trackingID: 0, x: 1000, y: 500)
        #expect(tracker.update([wrapped, none]).count == 2, "the seven-bit ID wraps to a new finger")
    }

    // MARK: Typed effects as factory blocks

    /// The tester's Buzz block is exactly the typed vibration at full amplitude and frequency
    /// byte 0x28: the encoder writes the controller's own fields, literal for literal.
    @Test func typedEffectsBecomeTheControllersFactoryBlocks() throws {
        let full = [Float](repeating: 1, count: 10)
        let buzz = try #require(DualSenseHID.TriggerProgram(.vibration(amplitudes: full, frequency: Float(0x28) / 255)))
        #expect(buzz.bytes == [0x26, 0xFF, 0x03, 0xFF, 0xFF, 0xFF, 0x3F, 0x00, 0x00, 0x28, 0x00])
        let feedback = try #require(DualSenseHID.TriggerProgram(.feedback(strengths: full)))
        #expect(feedback.bytes == [0x21, 0xFF, 0x03, 0xFF, 0xFF, 0xFF, 0x3F, 0, 0, 0, 0])
        let weapon = try #require(DualSenseHID.TriggerProgram(.weapon(start: 2.0 / 9, end: 8.0 / 9, strength: 1)))
        #expect(weapon.bytes == [0x25, 0x04, 0x01, 0x07, 0, 0, 0, 0, 0, 0, 0])
        #expect(DualSenseHID.TriggerProgram(.off) == .off)
    }

    @Test func eachEncodedBlockDecodesToItsEffectAtTheBlocksResolution() throws {
        let effects: [AdaptiveTriggerEffect] = [
            .feedback(strengths: [0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1, 0]),
            .vibration(amplitudes: [1, 0, 0.5, 0, 0, 0, 0, 0, 0, 0.25], frequency: 1),
            .weapon(start: 3.0 / 9, end: 6.0 / 9, strength: 0.5)
        ]
        for effect in effects {
            let program = try #require(DualSenseHID.TriggerProgram(effect))
            #expect(AdaptiveTriggerEffect.dualSense(type: program.mode, payload: program.parameters) == .effect(effect))
        }
        // A small nonzero strength stays nonzero: the first level, never off.
        let faint = try #require(DualSenseHID.TriggerProgram(.feedback(strengths: [0.01] + [Float](repeating: 0, count: 9))))
        #expect(Array(faint.parameters.prefix(3)) == [0x01, 0x00, 0x00])
    }

    @Test func anEffectTheBlockCannotHoldIsNotEncoded() {
        #expect(DualSenseHID.TriggerProgram(.weapon(start: 0.05, end: 0.5, strength: 1)) == nil, "start zone 0")
        #expect(DualSenseHID.TriggerProgram(.weapon(start: 0.5, end: 1, strength: 1)) == nil, "end zone 9")
        #expect(DualSenseHID.TriggerProgram(.feedback(strengths: [1, 1])) == nil)
        #expect(DualSenseHID.TriggerProgram(.feedback(strengths: [1.5] + [Float](repeating: 0, count: 9))) == nil)
        #expect(DualSenseHID.TriggerProgram(.vibration(amplitudes: [Float](repeating: 1, count: 10), frequency: .nan)) == nil)
    }

    /// SDL classifies report 0x01 of 78 bytes as Bluetooth's simple report: its bytes at the
    /// record offsets are not contact records, so it is never decoded as touch.
    @Test func theSimpleBluetoothReportOf78BytesCarriesNoTouchInformation() {
        let simple = [UInt8(0x01)] + [UInt8](repeating: 0, count: 77)
        #expect(DualSenseHID.touchRecords(simple) == nil)
        #expect(DualSenseHID.touchpadClick(simple) == nil)
        #expect(DualSenseHID.touchRecords(DualSenseHID.frame(reportID: 0x01, [UInt8](repeating: 0, count: 77))) == nil)
        #expect(DualSenseHID.touchRecords([UInt8(0x01)] + [UInt8](repeating: 0x80, count: 63)) != nil, "USB's 64 still decodes")
    }

    /// Apple's weapon effect is off at strength 0; the block says so, never its first level.
    @Test func aWeaponOfStrengthZeroIsOff() throws {
        #expect(DualSenseHID.TriggerProgram(.weapon(start: 3.0 / 9, end: 6.0 / 9, strength: 0)) == .off)
        let half = try #require(DualSenseHID.TriggerProgram(.weapon(start: 3.0 / 9, end: 6.0 / 9, strength: 0.5)))
        #expect(half.bytes == [0x25, 0x48, 0x00, 0x03, 0, 0, 0, 0, 0, 0, 0])
        #expect(DualSenseHID.TriggerProgram(.weapon(start: 3.0 / 9, end: 6.0 / 9, strength: -0.1)) == nil, "outside 0...1")
        #expect(DualSenseHID.TriggerProgram(.weapon(start: 3.0 / 9, end: 6.0 / 9, strength: .nan)) == nil)
    }

    /// A 77-byte buffer under report 0x01 is the simple report's payload without its ID, even
    /// when its first byte happens to equal the ID.
    @Test func aPayloadOnlySimpleReportIsNotReadAsAnIDLeadingFrame() {
        let payload = [UInt8(0x01)] + [UInt8](repeating: 0, count: 76)
        #expect(DualSenseHID.frame(reportID: 0x01, payload).count == 78)
        #expect(DualSenseHID.touchRecords(DualSenseHID.frame(reportID: 0x01, payload)) == nil)
        let usb = [UInt8(0x01)] + [UInt8](repeating: 0x80, count: 63)
        #expect(DualSenseHID.frame(reportID: 0x01, usb) == usb, "a complete USB frame keeps its ID")
        #expect(DualSenseHID.frame(reportID: 0x01, Array(usb.dropFirst())) == usb, "a USB payload gains it")
    }
}
