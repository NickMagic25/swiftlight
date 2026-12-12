#if os(macOS)
import Foundation
import IOKit.hid
import Testing
@testable import SwiftlightApp

struct MacSteamControllerReaderTests {
    @Test func matchingAnEmptyPuckDoesNotClaimAnyOfItsFourSlots() {
        let events = Events()
        let output = Output()
        let reader = MacSteamControllerReader(publish: events.append)
        for id in UInt(1)...4 { reader.matched(output.interface(id: id), status: kIOReturnSuccess, now: 1) }
        reader.maintain(now: 2)
        #expect(output.writes.isEmpty)
        #expect(events.values.isEmpty)
    }

    @Test func stateAnnouncesDespiteRejectedFeatureWriteAndReconnectGetsNewIdentity() {
        let events = Events()
        let output = Output()
        output.writeStatus = kIOReturnError
        let reader = MacSteamControllerReader(publish: events.append)
        reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 1)
        var state = [UInt8](repeating: 0, count: 54)
        state[0] = 0x42
        func send(_ report: [UInt8], at now: TimeInterval) {
            report.withUnsafeBufferPointer { reader.receive(id: 1, reportID: UInt32(report[0]), bytes: $0, now: now) }
        }
        send(state, at: 1)
        send(state, at: 1.01)
        #expect(events.values == [.input(1)])
        #expect(output.writes.count == 1)
        output.writeStatus = kIOReturnSuccess
        reader.maintain(now: 2)
        #expect(output.writes.count == 2)
        state[2] = 1
        send(state, at: 2)
        send([0x46, 1], at: 2)
        send([0x46, 2], at: 3)
        send(state, at: 3)
        #expect(events.values == [.input(1), .input(1), .removed(1), .input(2)])
    }

    @Test func reopensOnlyDeniedInterfacesWhenPermissionBecomesAvailable() {
        let events = Events()
        let denied = Output(), healthy = Output()
        var permitted = false
        let reader = MacSteamControllerReader(canMonitorInput: { permitted }, publish: events.append)
        reader.matched(denied.interface(id: 1), status: kIOReturnNotPermitted, now: 0)
        reader.matched(healthy.interface(id: 2), status: kIOReturnSuccess, now: 0)
        reader.matched(denied.interface(id: 1), status: kIOReturnNotPermitted, now: 0)
        reader.maintain(now: 3)
        #expect(events.values == [.denied(false)])
        #expect(denied.reopens == 0)
        permitted = true
        denied.reopenStatus = kIOReturnNotPermitted
        reader.maintain(now: 4)
        reader.maintain(now: 5)
        #expect(denied.reopens == 1)
        #expect(events.values == [.denied(false), .denied(true)])
        denied.reopenStatus = kIOReturnSuccess
        reader.maintain(now: 9)
        #expect(denied.reopens == 2 && healthy.reopens == 0)
        #expect(events.values.last == .restored)
        #expect(denied.writes.isEmpty)
    }

    @Test func cableOrBLEConfiguresOnAttachAndWaitsForActualState() {
        let events = Events()
        let output = Output()
        let reader = MacSteamControllerReader(publish: events.append)
        for (id, product) in [(UInt(1), 0x1302), (UInt(2), 0x1303)] {
            reader.matched(output.interface(id: id, product: product), status: kIOReturnSuccess, now: 0)
        }
        #expect(output.writes.count == 2)
        #expect(events.values.isEmpty)
    }

    private enum Observed: Equatable { case input(UInt64), removed(UInt64), denied(Bool), restored }
    private final class Events: @unchecked Sendable {
        // The in-process fixtures drive all reader callbacks synchronously, on one test thread.
        var values: [Observed] = []
        func append(_ event: MacSteamControllerReader.Event) {
            switch event {
            case let .input(id, _): values.append(.input(id))
            case let .removed(id): values.append(.removed(id))
            case let .accessDenied(granted): values.append(.denied(granted))
            case .accessRestored: values.append(.restored)
            }
        }
    }
    private final class Output {
        var writeStatus = kIOReturnSuccess
        var reopenStatus = kIOReturnSuccess
        var reopens = 0
        var writes: [[UInt8]] = []
        func interface(id: UInt, product: Int = 0x1304) -> MacSteamControllerReader.Interface {
            .init(id: id, product: product, reopen: { self.reopens += 1; return self.reopenStatus },
                  write: { _, report in self.writes.append(report); return self.writeStatus })
        }
    }
}
#endif
