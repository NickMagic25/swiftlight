import Foundation
import Testing
@testable import MoonlightControllerCore

struct SteamControllerCaptureOwnershipTests {
    // A rate from a capture that does not own the current link is not cached: it cannot reach
    // the next link the owner starts (the earlier code cached before the identity check).
    @Test func motionRateIsCachedOnlyAfterTheIdentityCheck() {
        let owner = UUID(), stale = UUID()
        var capture = SteamControllerCaptureOwnership()
        capture.attach(owner)
        let otherCapture = capture.setMotionRate(stale, id: 1, link: 1, sensor: .gyroscope, hz: 250)
        let otherLink = capture.setMotionRate(owner, id: 2, link: 1, sensor: .gyroscope, hz: 250)
        let noLink = capture.setMotionRate(owner, id: 1, link: nil, sensor: .gyroscope, hz: 250)
        #expect(!otherCapture && !otherLink && !noLink, "another capture, another link, no current link")
        #expect(capture.motionRates.isEmpty)
        let applied = capture.setMotionRate(owner, id: 1, link: 1, sensor: .accelerometer, hz: 100)
        #expect(applied)
        #expect(capture.motionRates == [.accelerometer: 100], "kept for the owner's reconnect")
    }

    // Resume, feedback and stop act only for the owning capture.
    @Test func onlyTheOwnerActsAndAStaleStopChangesNothing() {
        let first = UUID(), second = UUID()
        var capture = SteamControllerCaptureOwnership()
        #expect(!capture.owns(first), "no capture before attach: resume does nothing")
        capture.attach(first)
        let applied = capture.setMotionRate(first, id: 1, link: 1, sensor: .gyroscope, hz: 250)
        #expect(applied)
        capture.attach(second)
        #expect(capture.motionRates.isEmpty, "a new capture starts without the old one's rates")
        #expect(!capture.owns(first) && !capture.admits(first, id: 1, link: 1))
        let staleStop = capture.detach(first)
        #expect(!staleStop, "the replaced capture's late stop does not end the current one")
        #expect(capture.owns(second) && capture.admits(second, id: 1, link: 1))
        let stop = capture.detach(second)
        #expect(stop && capture.token == nil)
        let again = capture.detach(second)
        #expect(!again, "a second stop is a no-op")
    }

    // QA Q5 / R1 F4 / R2-3: the mobile capture's stop completed while its restoration writes were
    // still outstanding. The stop now waits for every write its link issued, with the actual
    // BLE link's restore supplying them. This covers the decisions the CoreBluetooth adapter
    // executes; the adapter's delegate wiring runs only on iOS with a real peripheral.
    @Test func aCaptureStopWaitsForItsRestorationWrites() {
        let gatt = OwnerTaggedGATT()
        let link = SteamControllerBLELink(connectionID: 7, gatt: gatt, now: 0) { _ in }
        let token = UUID(), peripheral = UUID()
        var stops = SteamControllerCaptureStops()
        stops.linkStarted(7, capture: token, peripheral: peripheral)
        gatt.owner = 7
        link.notified(reportID: 0x45, payload: [UInt8](repeating: 0, count: 45), now: 0)   // configures: one write
        link.restore()                                                                   // stopAll + lizard mode
        gatt.owner = nil                                                                 // the link ended
        let outstanding = gatt.pending(owner: 7)
        #expect(outstanding == 1 + SteamHapticReport.stopAll.count + 1, "the configure, every engine stop and the settings restore")
        #expect(stops.stop(token, outstanding: gatt.pending(owner:)) == [.scheduleDeadline(token)])
        #expect(stops.stop(token, outstanding: gatt.pending(owner:)).isEmpty, "a second stop joins the first")
        #expect(stops.writeCompleted(owner: 8).isEmpty, "another link's completion does not count")
        #expect(stops.writeCompleted(owner: nil).isEmpty)
        for _ in 1..<outstanding { #expect(stops.writeCompleted(owner: gatt.complete()).isEmpty) }
        #expect(stops.writeCompleted(owner: gatt.complete()) == [.cancelDeadline(token), .complete(token)], "after the last write")
        #expect(!stops.stopping(token) && stops.deadline(token).isEmpty, "completes once")
        #expect(stops.stop(token, outstanding: gatt.pending(owner:)) == [.complete(token)], "a later stop finds nothing left")
    }

    @Test func aCaptureStopEndsAtTheDeadlineOrWithItsConnection() {
        let a = UUID(), b = UUID(), idle = UUID(), peripheral = UUID()
        var stops = SteamControllerCaptureStops()
        #expect(stops.stop(idle) { _ in 5 } == [.complete(idle)], "started no link: nothing to wait for")
        stops.linkStarted(1, capture: a, peripheral: peripheral)
        #expect(stops.stop(a) { _ in 0 } == [.complete(a)], "every write already completed")
        stops.linkStarted(2, capture: a, peripheral: peripheral)
        #expect(stops.stop(a) { _ in 3 } == [.scheduleDeadline(a)], "a later capture with the same token value waits again")
        #expect(stops.deadline(a) == [.cancelDeadline(a), .complete(a)], "a write that never completes is bounded")
        stops.linkStarted(3, capture: b, peripheral: peripheral)
        #expect(stops.stop(b) { _ in 2 } == [.scheduleDeadline(b)])
        #expect(stops.connectionEnded(peripheral: peripheral) == [.cancelDeadline(b), .complete(b)], "no write completes once disconnected")
        stops.linkStarted(4, capture: b, peripheral: UUID())
        #expect(stops.stop(b) { _ in 1 } == [.scheduleDeadline(b)])
        #expect(stops.allConnectionsEnded() == [.cancelDeadline(b), .complete(b)], "radio off ends every connection")
        #expect(stops.pending.isEmpty && stops.links.isEmpty)
    }

    // QA N8: a stale report gap retired the capture's link (no restore) while its configure write
    // was outstanding; the stop then saw no current link and completed at once. The link stays
    // the capture's own until it stops, so the stop waits for that write.
    @Test func aStopWaitsForALinkRetiredBeforeIt() {
        let gatt = OwnerTaggedGATT()
        let link = SteamControllerBLELink(connectionID: 3, gatt: gatt, now: 0) { _ in }
        let token = UUID()
        var stops = SteamControllerCaptureStops()
        stops.linkStarted(3, capture: token, peripheral: UUID())
        gatt.owner = 3
        link.notified(reportID: 0x45, payload: [UInt8](repeating: 0, count: 45), now: 0)
        #expect(link.tick(now: 4) == .stale, "the actual link retires itself after the report gap")
        gatt.owner = nil                                                                 // endLink(restore: false)
        #expect(gatt.pending(owner: 3) == 1)
        #expect(stops.stop(token, outstanding: gatt.pending(owner:)) == [.scheduleDeadline(token)], "not complete with a write outstanding")
        #expect(stops.writeCompleted(owner: gatt.complete()) == [.cancelDeadline(token), .complete(token)])
    }

    // R2-3a and R1's related edge: a link restored before its capture's stop (the background
    // cancel moves it to a draining port; another capture's start restores it). Its capture's
    // stop still waits for those writes, and only for its own links' writes.
    @Test func aStopWaitsForItsOwnLinksRestoredEarlier() {
        let live = OwnerTaggedGATT(), draining = OwnerTaggedGATT()
        let first = UUID(), second = UUID(), peripheral = UUID()
        var stops = SteamControllerCaptureStops()
        stops.linkStarted(1, capture: first, peripheral: peripheral)
        let report = [UInt8](repeating: 0, count: 45)
        draining.owner = 1
        let firstLink = SteamControllerBLELink(connectionID: 1, gatt: draining, now: 0) { _ in }
        firstLink.notified(reportID: 0x45, payload: report, now: 0)
        firstLink.restore()                                        // restored by the cancel
        draining.owner = nil
        stops.linkStarted(2, capture: second, peripheral: peripheral)
        live.owner = 2
        let secondLink = SteamControllerBLELink(connectionID: 2, gatt: live, now: 0) { _ in }
        secondLink.notified(reportID: 0x45, payload: report, now: 0)
        secondLink.restore()
        live.owner = nil
        func outstanding(_ connection: UInt64) -> Int { live.pending(owner: connection) + draining.pending(owner: connection) }
        let restoreWrites = 1 + SteamHapticReport.stopAll.count + 1
        #expect(stops.stop(first, outstanding: outstanding) == [.scheduleDeadline(first)])
        #expect(stops.pending[first] == [1: .init(peripheral: peripheral, writes: restoreWrites)], "its own link, not the current one")
        for _ in 0..<restoreWrites { #expect(stops.writeCompleted(owner: live.complete()).isEmpty, "another capture's writes") }
        for _ in 1..<restoreWrites { #expect(stops.writeCompleted(owner: draining.complete()).isEmpty) }
        #expect(stops.writeCompleted(owner: draining.complete()) == [.cancelDeadline(first), .complete(first)])
        #expect(stops.stop(second, outstanding: outstanding) == [.complete(second)], "its writes already completed")
    }

    // QA N6: one peripheral's disconnect completed every pending stop, including one waiting on
    // another peripheral's seven writes. Only the ended connection's waits end now.
    @Test func onePeripheralsDisconnectEndsOnlyItsOwnWaits() {
        let old = UUID(), replacement = UUID(), oldPeripheral = UUID(), newPeripheral = UUID()
        var stops = SteamControllerCaptureStops()
        stops.linkStarted(1, capture: old, peripheral: oldPeripheral)
        stops.linkStarted(2, capture: replacement, peripheral: newPeripheral)
        #expect(stops.stop(old) { _ in 2 } == [.scheduleDeadline(old)])
        #expect(stops.stop(replacement) { _ in 7 } == [.scheduleDeadline(replacement)])
        #expect(stops.connectionEnded(peripheral: oldPeripheral) == [.cancelDeadline(old), .complete(old)])
        #expect(stops.stopping(replacement) && stops.pending[replacement]?[2]?.writes == 7, "still waiting for its 7 writes")
        #expect(stops.connectionEnded(peripheral: oldPeripheral).isEmpty, "a late duplicate changes nothing")
        for _ in 1..<7 { #expect(stops.writeCompleted(owner: 2).isEmpty) }
        #expect(stops.writeCompleted(owner: 2) == [.cancelDeadline(replacement), .complete(replacement)])
    }

    // A capture with links on two connections waits for both, and one connection ending leaves
    // the other's wait.
    @Test func aStopWaitsAcrossItsConnections() {
        let token = UUID(), first = UUID(), second = UUID()
        var stops = SteamControllerCaptureStops()
        stops.linkStarted(1, capture: token, peripheral: first)
        stops.linkStarted(2, capture: token, peripheral: second)
        #expect(stops.stop(token) { $0 == 1 ? 1 : 2 } == [.scheduleDeadline(token)])
        #expect(stops.connectionEnded(peripheral: first).isEmpty)
        #expect(stops.writeCompleted(owner: 2).isEmpty)
        #expect(stops.writeCompleted(owner: 2) == [.cancelDeadline(token), .complete(token)])
    }
}

/// Records each write with the link that owns the port at that moment, as the iOS adapter's
/// port does, and completes them in order.
private final class OwnerTaggedGATT: SteamControllerGATT {
    var owner: UInt64?
    private var writes: [UInt64?] = []
    func writeFeature(_ bytes: [UInt8]) { writes.append(owner) }
    func readFeature() {}
    func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool { writes.append(owner); return true }
    func pending(owner: UInt64) -> Int { writes.filter { $0 == owner }.count }
    func complete() -> UInt64? { writes.isEmpty ? nil : writes.removeFirst() }
}
