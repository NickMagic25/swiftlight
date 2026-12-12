import Foundation
import SwiftlightCore
import Testing
@testable import SwiftlightApp

struct SteamControllerBLELinkTests {
    private final class FakeGATT: SteamControllerGATT {
        enum Op: Equatable { case feature([UInt8]), read, output(UInt8, [UInt8]) }
        var ops: [Op] = []
        var outputIDs: Set<UInt8> = [0x80, 0x81, 0x82, 0x83, 0x84, 0x85]
        func writeFeature(_ bytes: [UInt8]) { ops.append(.feature(bytes)) }
        func readFeature() { ops.append(.read) }
        func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool {
            guard outputIDs.contains(reportID) else { return false }
            ops.append(.output(reportID, bytes)); return true
        }
    }
    private final class Events { var values: [NativeSteamControllerEvent] = [] }

    private func make(_ gatt: FakeGATT, _ events: Events, now: TimeInterval = 0) -> SteamControllerBLELink {
        SteamControllerBLELink(connectionID: 7, gatt: gatt, now: now) { events.values.append($0) }
    }
    /// BLE notifications carry 45 bytes without the 0x45 report ID.
    private func state(gyroX: Int16 = 0) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: 45)
        let raw = UInt16(bitPattern: gyroX); r[39] = UInt8(raw & 0xff); r[40] = UInt8(raw >> 8)
        return r
    }
    private func linkSettings(active: Bool) -> [UInt8] { Array(SteamControllerSettings.link(active: active, motion: true).dropFirst()) }

    @Test func firstNotificationConnectsThenSettingsThenAttributeQueriesInOrder() {
        let gatt = FakeGATT(), events = Events(), link = make(gatt, events)
        #expect(link.featureWritten(success: true, now: 0) == .active, "no stale completion effect")
        link.notified(reportID: 0x45, payload: state(), now: 1)
        guard case .connected(7, let info)? = events.values.first, info.transport == .bluetooth, !info.reportsBattery, case .input(7, _)? = events.values.dropFirst().first else {
            Issue.record("expected connected then input: \(events.values)"); return
        }
        #expect(gatt.ops == [.feature(linkSettings(active: true))])
        _ = link.featureWritten(success: true, now: 1)
        #expect(gatt.ops.last == .feature(Array(SteamControllerAttributes.queries[0].frame.dropFirst())))
        _ = link.featureWritten(success: true, now: 1)
        #expect(gatt.ops.last == .read)
        _ = link.featureRead([0x83, 5, 4, 9, 0, 0, 0], now: 1) // reply without the report ID
        _ = link.featureWritten(success: true, now: 1); _ = link.featureRead(nil, now: 1)          // device info fails
        _ = link.featureWritten(success: false, now: 1)                                           // unit serial write fails
        _ = link.featureWritten(success: true, now: 1); _ = link.featureRead([1, 0xAE, 3, 0, 0x42, 0x44], now: 1)
        guard case .attributes(7, let a)? = events.values.last else { Issue.record("no attributes"); return }
        #expect(a.transport == .bluetooth && a.firmwareBuildTime == 9 && a.boardSerial == "BD")
        #expect(a.unitSerial == nil && a.buildID == nil, "failed queries leave fields absent")
        // Keep-alive after a second.
        let count = gatt.ops.count
        _ = link.tick(now: 1.5); #expect(gatt.ops.count == count)
        _ = link.tick(now: 2.0); #expect(gatt.ops.last == .feature(linkSettings(active: true)))
    }

    @Test func attributesWaitForASuccessfulSettingsWriteAndFailuresRetire() {
        let gatt = FakeGATT(), events = Events(), link = make(gatt, events)
        link.notified(reportID: 0x45, payload: state(), now: 0)
        #expect(link.featureWritten(success: false, now: 0) == .active)
        #expect(gatt.ops.count == 1, "no attribute query after a failed write")
        _ = link.tick(now: 1); #expect(link.featureWritten(success: false, now: 1) == .active)
        _ = link.tick(now: 2); #expect(link.featureWritten(success: false, now: 2) == .retire)
        #expect(link.haptic([0x85, 0, 0x0c, 0], now: 3) == .retire)
    }

    @Test func outputsAreSerializedWithoutReportIDAndUnknownCharacteristicsFail() {
        let gatt = FakeGATT(), events = Events(), link = make(gatt, events)
        _ = link.haptic([0x85, 0, 0x0c, 0], now: 0)
        #expect(gatt.ops.isEmpty, "nothing before the controller is connected")
        link.notified(reportID: 0x47, payload: state(), now: 0)
        _ = link.featureWritten(success: true, now: 0)
        for _ in 0..<4 { _ = link.featureWritten(success: true, now: 0); _ = link.featureRead(nil, now: 0) }
        gatt.ops = []
        _ = link.haptic([0x85, 0, 0x0c, 0], now: 0)
        _ = link.haptic([0x83] + [UInt8](repeating: 1, count: 9), now: 0)
        #expect(gatt.ops == [.output(0x85, [0, 0x0c, 0])], "one write in flight")
        _ = link.outputWritten(success: true, now: 0)
        #expect(gatt.ops.last == .output(0x83, [UInt8](repeating: 1, count: 9)))
        _ = link.outputWritten(success: true, now: 0)
        gatt.outputIDs = [0x80]
        _ = link.haptic([0x84] + [UInt8](repeating: 2, count: 8), now: 0)
        #expect(gatt.ops.count == 2, "no characteristic: dropped, not written elsewhere")
        _ = link.hostSettings(command: 0x87, triples: [9, 1, 0, 30, 1, 0], now: 0)
        #expect(gatt.ops.last == .feature(Array(SteamControllerSettings.feature(0x87, length: 3, payload: [30, 1, 0]).dropFirst())))
    }

    @Test func motionIsGatedByTheHostRateAndStaleLinksEnd() {
        let gatt = FakeGATT(), events = Events(), link = make(gatt, events)
        link.notified(reportID: 0x45, payload: state(gyroX: 100), now: 0)
        #expect(!events.values.contains { if case .motion = $0 { true } else { false } })
        link.setMotionRate(.gyroscope, hz: 250)
        link.notified(reportID: 0x45, payload: state(gyroX: 200), now: 0.1)
        guard case .motion(7, let samples)? = events.values.last else { Issue.record("no motion"); return }
        #expect(samples.map(\.sensor) == [.gyroscope])
        #expect(abs(samples[0].x - 200 * SteamControllerIMU.gyroDegreesPerCount) < 1e-4)
        #expect(link.tick(now: 3.2) == .stale)
    }

    @Test func restoreStopsEveryEngineThenReturnsLizardMode() {
        let gatt = FakeGATT(), events = Events(), link = make(gatt, events)
        link.restore()
        #expect(gatt.ops.isEmpty, "nothing to restore before a connection")
        let other = make(gatt, events)
        other.notified(reportID: 0x45, payload: state(), now: 0)
        gatt.ops = []
        other.restore()
        #expect(gatt.ops == SteamHapticReport.stopAll.map { .output($0[0], Array($0.dropFirst())) } + [.feature(linkSettings(active: false))])
    }
}
