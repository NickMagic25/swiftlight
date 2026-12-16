import Foundation
import Testing
@testable import SwiftlightApp
import MoonlightAppleControllers
#if os(macOS)
import IOKit.hid
#endif

struct RumbleDiagnosticsTests {
    @Test func disabledDiagnosticsRecordAndEmitNothing() {
        let lines = Lines()
        let diagnostics = RumbleDiagnostics(enabled: false, interval: .seconds(3600), emit: lines.append)
        diagnostics.received(index: 0, low: 1, high: 1, route: .steamHID(connection: 1))
        diagnostics.hidDelivery(connection: 1, delivered: true)
        diagnostics.hidWrite(connection: 1, nonzero: true, status: 0)
        diagnostics.flush()
        #expect(lines.values.isEmpty)
    }

    /// GameController haptics outcomes are rare and bounded per attachment, so each is logged
    /// as it happens: slot, route number and CoreHaptics error code only.
    @Test func hapticsRouteOutcomesAreLoggedOnlyWhenEnabled() {
        let off = Lines()
        RumbleDiagnostics(enabled: false, emit: off.append).haptics(slot: 0, route: 1, failureCode: -4810)
        #expect(off.values.isEmpty)

        let lines = Lines()
        let diagnostics = RumbleDiagnostics(enabled: true, emit: lines.append)
        diagnostics.haptics(slot: 0, route: 1, failureCode: -4810)
        diagnostics.haptics(slot: 0, route: 2, failureCode: nil)
        #expect(lines.values == ["slot 0 GameController haptics route 1 failed: CoreHaptics code -4810",
                                 "slot 0 GameController haptics now play through route 2"])
    }

    @Test func oneSummaryCorrelatesCallbackRouteQueueHopAndWritesForASlot() {
        let lines = Lines()
        let diagnostics = RumbleDiagnostics(enabled: true, interval: .seconds(3600), emit: lines.append)
        diagnostics.received(index: 0, low: 0x8000, high: 0xffff, route: .steamHID(connection: 7))
        diagnostics.received(index: 0, low: 0, high: 0, route: .steamHID(connection: 7))
        diagnostics.hidDelivery(connection: 7, delivered: true)
        diagnostics.hidDelivery(connection: 7, delivered: false)
        diagnostics.hidWrite(connection: 7, nonzero: true, status: 0)
        diagnostics.hidWrite(connection: 7, nonzero: true, status: Int32(bitPattern: 0xe00002d8))
        diagnostics.hidWrite(connection: 7, nonzero: false, status: 0)
        diagnostics.received(index: 1, low: 0, high: 0, route: .noOutput)
        diagnostics.received(index: 9, low: 5, high: 0, route: .noStream)
        diagnostics.flush()
        #expect(lines.values == [
            "rumble slot 0: callbacks start 1 stop 1 peak low 50% high 100%; route steam-hid 2 gc-haptics 0 no-stream 0 no-output 0; hid delivered 1 dropped 1; writes nonzero 2 failed 1, stop 1 failed 0, last IOReturn 0xe00002d8",
            "rumble slot 1: callbacks start 0 stop 1 peak low 0% high 0%; route steam-hid 0 gc-haptics 0 no-stream 0 no-output 1; hid delivered 0 dropped 0; writes nonzero 0 failed 0, stop 0 failed 0",
            "rumble slot other: callbacks start 1 stop 0 peak low 0% high 0%; route steam-hid 0 gc-haptics 0 no-stream 1 no-output 0; hid delivered 0 dropped 0; writes nonzero 0 failed 0, stop 0 failed 0"])
        // The window resets; an idle flush emits nothing.
        diagnostics.flush()
        #expect(lines.values.count == 3)
    }

    @Test func summariesStopAtTheLimitWithOneNotice() {
        let lines = Lines()
        let diagnostics = RumbleDiagnostics(enabled: true, interval: .seconds(3600), maxSummaries: 2, emit: lines.append)
        for _ in 0..<4 {
            diagnostics.received(index: 0, low: 1, high: 0, route: .gameController)
            diagnostics.flush()
        }
        #expect(lines.values.count == 3)
        #expect(lines.values.last == "rumble diagnostics: summary limit 2 reached; relaunch to trace again")
    }

    @Test func activityFlushesAutomaticallyOnceAfterTheInterval() async throws {
        let lines = Lines()
        let diagnostics = RumbleDiagnostics(enabled: true, interval: .milliseconds(50), emit: lines.append)
        for _ in 0..<100 { diagnostics.received(index: 2, low: 1, high: 0, route: .gameController) }
        for _ in 0..<40 where lines.values.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(lines.values.count == 1)
        #expect(lines.values.first?.hasPrefix("rumble slot 2: callbacks start 100 stop 0") == true)
    }

    #if os(macOS)
    @Test func readerReportsQueueHopAndHIDWritesWithoutChangingOutput() {
        let lines = Lines()
        let diagnostics = RumbleDiagnostics(enabled: true, interval: .seconds(3600), emit: lines.append)
        let output = Output()
        // The package reports structured facts; the app maps them into its own counters.
        let reader = MacSteamControllerReader(diagnostics: { ControllerHub.record($0, diagnostics) }) { _ in }
        var state = [UInt8](repeating: 0, count: 54)
        state[0] = 0x42
        MacSteamControllerReader.queue.sync {
            reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 1)
            state.withUnsafeBufferPointer { reader.receive(id: 1, reportID: 0x42, bytes: $0, now: 1) }
        }
        // ControllerHub records the route before the hop; connection 1 is this link.
        diagnostics.received(index: 0, low: 0x1234, high: 0, route: .steamHID(connection: 1))
        reader.rumble(id: 1, low: 0x1234, high: 0)
        diagnostics.received(index: 0, low: 0, high: 0, route: .steamHID(connection: 1))
        reader.rumble(id: 1, low: 0, high: 0)
        reader.rumble(id: 2, low: 1, high: 1)
        MacSteamControllerReader.queue.sync {}
        // Output reports only: the link's feature-1 settings and attribute queries are not rumble.
        let writes = MacSteamControllerReader.queue.sync { output.writes.filter { $0.first == 0x80 } }
        #expect(writes.count == 2)
        #expect(writes.elementsEqual([[0x80, 0, 0, 0, 0x34, 0x12, 0, 0, 0, 0], [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0]]))
        diagnostics.flush()
        #expect(lines.values == [
            "rumble slot 0: callbacks start 1 stop 1 peak low 7% high 0%; route steam-hid 2 gc-haptics 0 no-stream 0 no-output 0; hid delivered 2 dropped 0; writes nonzero 1 failed 0, stop 1 failed 0",
            "rumble slot other: callbacks start 0 stop 0 peak low 0% high 0%; route steam-hid 0 gc-haptics 0 no-stream 0 no-output 0; hid delivered 0 dropped 1; writes nonzero 0 failed 0, stop 0 failed 0"])
    }

    private final class Output: @unchecked Sendable {
        // Mutated only on the reader's HID queue or while the test holds it with sync.
        var writes: [[UInt8]] = []
        func interface(id: UInt) -> MacSteamControllerReader.Interface {
            .init(id: id, product: 0x1304, reopen: { kIOReturnSuccess },
                  write: { _, report in self.writes.append(report); return kIOReturnSuccess })
        }
    }
    #endif

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] { lock.withLock { stored } }
        func append(_ line: String) { lock.withLock { stored.append(line) } }
    }
}
