import Foundation
import Testing
import MoonlightControllerCore

struct SteamControllerReportTests {
    @Test func rejectsTruncatedAndNonStateReports() {
        for (id, length): (UInt8, Int) in [(0x42, 53), (0x45, 45), (0x47, 45), (0x43, 64), (0x46, 64)] {
            var bytes = [UInt8](repeating: 0, count: length)
            bytes[0] = id
            #expect(bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)) == nil)
        }
        #expect([UInt8]().withUnsafeBufferPointer(SteamControllerReport.init(bytes:)) == nil)
    }

    /// Triggers below 13% of full scale read as released; 4259/32767 is just under, 4260 just over.
    @Test func triggerThresholdIsThirteenPercent() throws {
        func report(left: UInt16, right: UInt16) throws -> SteamControllerReport {
            var bytes = [UInt8](repeating: 0, count: 46)
            bytes[0] = 0x45
            bytes[6] = UInt8(left & 0xff); bytes[7] = UInt8(left >> 8)
            bytes[8] = UInt8(right & 0xff); bytes[9] = UInt8(right >> 8)
            return try #require(bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
        }
        let edge = try report(left: 4259, right: 4260)
        #expect(edge.state.leftTrigger == 0)
        #expect(edge.state.rightTrigger > 0)
    }

    @Test(arguments: [UInt8(0x42), 0x45, 0x47])
    func axesGripsClicksAndTwoContacts(id: UInt8) throws {
        var bytes = [UInt8](repeating: 0, count: id == 0x42 ? 54 : 46)
        bytes[0] = id
        // A, upper-right grip, both pad touches, left pad click, left grip touch.
        bytes[2] = 0x81
        bytes[4] = 0x20
        bytes[5] = 0x26
        func setWord(_ offset: Int, _ value: UInt16) {
            bytes[offset] = UInt8(truncatingIfNeeded: value)
            bytes[offset + 1] = UInt8(value >> 8)
        }
        setWord(6, 32767)
        setWord(8, 48)
        setWord(10, 12)
        setWord(12, 24)
        setWord(14, 0x8000)
        setWord(16, 32767)
        let offset = id == 0x47 ? 20 : 18
        setWord(offset, 0x4000)
        setWord(offset + 2, 0xc000)
        setWord(offset + 4, 0x4000)
        setWord(offset + 6, 0x8000)
        setWord(offset + 8, 0x8000)
        setWord(offset + 10, 0xffff)
        let report = try #require(bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
        #expect(report.state.buttons.rawValue == 0x04511000)
        #expect(report.state.leftTrigger == 255 && report.state.rightTrigger == 0)
        #expect(report.state.leftX == 0 && report.state.leftY == 0)
        #expect(report.state.rightX == -32767 && report.state.rightY == 32767)
        let left = try #require(report.leftPad), right = try #require(report.rightPad)
        #expect(left.x == 0.75 && left.y == 0.75 && left.pressure == 0.5)
        #expect(right.x == 0 && right.y == 1 && right.pressure == 1)
    }
}
