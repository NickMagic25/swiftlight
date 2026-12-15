#if os(macOS)
import Foundation
import IOKit.hid
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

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
        #expect(events.values == [.connected(1), .input(1)])
        #expect(output.configures == 1)
        output.writeStatus = kIOReturnSuccess
        reader.maintain(now: 2)
        #expect(output.configures == 2)
        state[2] = 1
        send(state, at: 2)
        send([0x46, 1], at: 2)
        send([0x46, 2], at: 3)
        send(state, at: 3)
        #expect(events.values == [.connected(1), .input(1), .input(1), .removed(1), .connected(2), .input(2)])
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
        #expect(output.configures == 2)
        #expect(events.values.isEmpty)
    }

    private func state(_ id: UInt8 = 0x42) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: id == 0x42 ? 54 : 46); r[0] = id; return r
    }
    private func send(_ reader: MacSteamControllerReader, _ report: [UInt8], id: UInt = 1, at now: TimeInterval) {
        report.withUnsafeBufferPointer { reader.receive(id: id, reportID: UInt32(report[0]), bytes: $0, now: now) }
    }

    // The stop completion is the quiescence point: it follows the restoration writes and the
    // last published event, a second stop joins it, and nothing is published afterwards.
    @Test func stopCompletesAfterRestorationAndTheLastEventAndJoinsLaterStops() async {
        let output = Output()
        let order = OrderLog()
        let reader = MacSteamControllerReader(publish: { event in
            if case .removed = event { order.append("removed") }
        })
        MacSteamControllerReader.queue.sync {
            reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 1)
            send(reader, state(0x45), at: 2)
        }
        let configured = output.writes.count
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            reader.stop {
                order.append("completed after \(output.writes.count - configured) restoration writes")
                done.resume()
            }
        }
        #expect(output.writes.count > configured, "haptic stops and lizard mode restored")
        #expect(order.values == ["removed", "completed after \(output.writes.count - configured) restoration writes"])
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            reader.stop { order.append("joined"); done.resume() }
        }
        MacSteamControllerReader.queue.sync { send(reader, state(0x45), at: 3) }
        reader.rumble(id: 1, low: 1, high: 1)
        MacSteamControllerReader.queue.sync {}
        #expect(order.values.last == "joined" && order.values.filter { $0 == "removed" }.count == 1, "nothing after stop")
        #expect(output.outputs.allSatisfy { $0 != SteamHapticReport.rumbleReport(low: 1, high: 1) }, "late feedback is not written")
    }

    // A stop requested from the reader's own callback (its queue) cannot deadlock: stop never
    // waits on the executor its cleanup needs.
    @Test func stopFromInsideAPublishCallbackCompletes() async {
        let output = Output()
        let box = ReaderBox()
        let completed = OrderLog()
        let reader = MacSteamControllerReader(publish: { event in
            guard case .connected = event else { return }
            box.reader?.stop { completed.append("stopped") }
        })
        box.reader = reader
        MacSteamControllerReader.queue.sync {
            reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 1)
            send(reader, state(0x45), at: 2)
        }
        MacSteamControllerReader.queue.sync {}
        #expect(completed.values == ["stopped"])
    }

    @Test func linkEnablesRawIMUAndRestoresLizardModeWithHapticStopsOnStop() {
        let output = Output()
        let reader = MacSteamControllerReader(publish: { _ in })
        reader.matched(output.interface(id: 1, product: 0x1302), status: kIOReturnSuccess, now: 0)
        #expect(Array(output.writes[0].report.prefix(12)) == [1, 0x87, 9, 9, 0, 0, 48, 0x18, 0, 71, 0, 0])
        // A stale link is removed with the same restore as capture stop (stop needs an activated manager).
        reader.maintain(now: 5)
        let tail = output.writes.suffix(6)
        #expect(tail.prefix(5).map(\.report) == SteamHapticReport.stopAll)
        #expect(Array(tail.last!.report.prefix(12)) == [1, 0x87, 9, 9, 1, 0, 48, 0, 0, 71, 0, 0])
        let noMotion = Output()
        MacSteamControllerReader(offersMotion: false, publish: { _ in })
            .matched(noMotion.interface(id: 1, product: 0x1302), status: kIOReturnSuccess, now: 0)
        #expect(noMotion.writes[0].report[7] == 0)
    }

    @Test func motionFollowsTheRequestedRateAndBatteryIsCachedUntilConnection() {
        let events = Events(), output = Output()
        let reader = MacSteamControllerReader(publish: events.append)
        reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 0)
        var battery = [UInt8](repeating: 0, count: 15); battery[0] = 0x43; battery[1] = 2; battery[2] = 55
        var report = state(0x45)
        report[40] = 0x40 // gyro x
        send(reader, report, at: 1)
        send(reader, battery, at: 1.001)
        #expect(events.values == [.connected(1), .input(1), .battery(1, 55)], "no motion until requested")
        reader.setMotionRate(id: 1, sensor: .gyroscope, hz: 100)
        MacSteamControllerReader.queue.sync {}
        send(reader, report, at: 2)
        report[40] = 0x41
        send(reader, report, at: 2.005) // inside 10 ms
        send(reader, report, at: 2.020)
        send(reader, battery, at: 2.021)  // unchanged battery is not republished
        #expect(events.values.suffix(2) == [.motion(1, [2]), .motion(1, [2])], "\(events.values)")
        reader.setMotionRate(id: 1, sensor: .gyroscope, hz: 0)
        MacSteamControllerReader.queue.sync {}
        report[40] = 0x42
        send(reader, report, at: 3)
        #expect(events.values.last == .motion(1, [2]) && events.values.count == 5)
    }

    // QA RQ4 / R2 F4: the actual reader gate feeding a paused slot. A sample the paused slot
    // dropped must not keep an identical fresh sample from reaching the host after resume.
    @MainActor @Test func identicalGyroIsDeliveredAfterResumeThroughTheReaderGate() throws {
        let samples = MotionBox()
        let output = Output()
        let reader = MacSteamControllerReader(publish: { event in if case .motion(_, let s) = event { samples.append(s) } })
        reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 0)
        var report = state(0x45)
        send(reader, report, at: 1)
        reader.setMotionRate(id: 1, sensor: .gyroscope, hz: 100)
        MacSteamControllerReader.queue.sync {}
        var initial = state(0x45)
        initial[0] = 0x45
        let slot = NativeSteamSlot(index: 0, device: NativeSteamSlot.device(nil), presentation: SteamPresentations.steam,
            initial: try #require(initial.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))))
        let host = MotionRecorder()
        #expect(slot.announce(host, mask: 1) == .accepted)
        func deliver() { for batch in samples.take() { slot.motion(batch, sink: host) } }

        report[40] = 0x40                     // gyro A
        send(reader, report, at: 2); deliver()
        #expect(host.gyro.last.map { $0 != 0 } == true)
        _ = slot.pause(host, mask: 1)         // focus loss: zero sent
        #expect(host.gyro.last == 0)
        report[40] = 0x41                     // gyro B while paused: the gate admits it, the slot drops it
        send(reader, report, at: 2.02); deliver()
        #expect(host.gyro.last == 0)
        slot.resume()
        reader.resumeInput(epoch: 1)          // what ControllerManager.resume does
        MacSteamControllerReader.queue.sync {}
        send(reader, report, at: 2.04); deliver()   // the same B again
        #expect(host.gyro.last.map { $0 != 0 } == true, "the unchanged sample is sent after resume")
        send(reader, report, at: 2.06); deliver()
        #expect(host.gyro.count == 3, "steady-state dedup is unchanged")
    }

    @Test func nativeHapticsAreWrittenAsOutputReportsAndInvalidOnesDropped() {
        let output = Output()
        let reader = MacSteamControllerReader(publish: { _ in })
        MacSteamControllerReader.queue.sync {
            reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 0)
            send(reader, state(), at: 0)
        }
        reader.haptic(id: 1, report: [0x85, 0, 0x0c, 0])
        reader.haptic(id: 1, report: [0x85, 0, 0x0c])     // wrong length
        reader.haptic(id: 1, report: [0x81, 3, 1, 0, 0, 0, 1, 0]) // invalid side
        reader.haptic(id: 9, report: [0x82, 0, 0, 0])     // unknown connection
        MacSteamControllerReader.queue.sync {}
        #expect(output.outputs == [[0x85, 0, 0x0c, 0]])
    }

    @Test func everyHapticFamilyIsWrittenByteExactInOrderWithRepeatsAndStops() {
        let output = Output()
        let reader = MacSteamControllerReader(publish: { _ in })
        MacSteamControllerReader.queue.sync {
            reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 0)
            send(reader, state(), at: 0)
        }
        let reports: [[UInt8]] = [
            [0x81, 1, 0x10, 0, 0x20, 0, 3, 0],          // pulse, right pad
            [0x81, 1, 0x10, 0, 0x20, 0, 3, 0],          // an identical repeat is a new effect
            [0x82, 2, 7, 0],                            // command, both pads
            [0x83, 0, 1, 2, 3, 4, 5, 6, 7, 8],          // LFO tone
            [0x84, 0, 1, 2, 3, 4, 5, 6, 7],             // log sweep
            [0x85, 0, 0x0c, 0],                         // script
            [0x85, 0, 0x0c, 0],
            [0x82, 1, 0, 0],                            // command stop, right pad
            [0x81, 0, 0, 0, 0, 0, 0, 0],                // pulse stop, left pad
        ]
        for report in reports { reader.haptic(id: 1, report: report) }
        MacSteamControllerReader.queue.sync {}
        #expect(Array(output.outputs.prefix(reports.count)) == reports)
        // Motors last: a held rumble may refresh, so only its first write is compared.
        reader.haptic(id: 1, report: [0x80, 0, 0, 0, 0x34, 0x12, 0, 0x78, 0x56, 0])
        MacSteamControllerReader.queue.sync {}
        #expect(output.outputs.dropFirst(reports.count).first == [0x80, 0, 0, 0, 0x34, 0x12, 0, 0x78, 0x56, 0])
    }

    @Test func loadDefaultsIsFollowedByTheLinkSettingsOnBluetooth() {
        let output = Output()
        let reader = MacSteamControllerReader(publish: { _ in })
        MacSteamControllerReader.queue.sync {
            reader.matched(output.interface(id: 1, product: 0x1303), status: kIOReturnSuccess, now: 0)
            send(reader, state(0x45), at: 0)
        }
        let before = output.writes.count
        reader.hostSettings(id: 1, command: 0x8E, triples: [])
        reader.hostSettings(id: 1, command: 0x87, triples: [9, 1, 0, 48, 0, 0, 71, 1, 0])  // only reserved ids
        reader.hostSettings(id: 1, command: 0x87, triples: [76, 4])                     // malformed
        MacSteamControllerReader.queue.sync {}
        let written = output.writes.dropFirst(before).map(\.report)
        #expect(written.count == 2)
        #expect(Array(written.first?.prefix(3) ?? []) == [1, 0x8E, 0])
        #expect(written.last == SteamControllerSettings.link(active: true, motion: true))
    }

    @Test func hostSettingsReachOnlyBluetoothLinksWithoutReservedIds() {
        for (product, expected) in [(0x1303, true), (0x1302, false), (0x1304, false)] {
            let output = Output()
            let reader = MacSteamControllerReader(publish: { _ in })
            MacSteamControllerReader.queue.sync {
                reader.matched(output.interface(id: 1, product: product), status: kIOReturnSuccess, now: 0)
                send(reader, state(product == 0x1302 ? 0x42 : 0x45), at: 0)
            }
            let before = output.writes.count
            reader.hostSettings(id: 1, command: 0x87, triples: [9, 1, 0, 76, 4, 0])
            MacSteamControllerReader.queue.sync {}
            let written = output.writes.dropFirst(before).map(\.report)
            #expect(written.isEmpty == !expected)
            if expected { #expect(Array(written[0].prefix(6)) == [1, 0x87, 3, 76, 4, 0]) }
        }
    }

    @Test func attributesAreReadOnceAfterTheFirstSuccessfulConfigure() {
        let events = Events(), output = Output()
        output.replies = [
            [1, 0x83, 10, 4, 0x10, 0, 0, 0, 9, 3, 0, 0, 0],
            [1, 0xF2, 25, 0, 1, 0, 0, 0, 2, 0, 0, 0] + Array("ABCDEF".utf8) + [UInt8](repeating: 0, count: 10),
            [1, 0xAE, 4, 1, 0x55, 0x4e, 0x49],
            [0xAE, 3, 0, 0x42, 0x44], // a reply without the ID byte
        ]
        let reader = MacSteamControllerReader(publish: events.append)
        reader.matched(output.interface(id: 1, product: 0x1303), status: kIOReturnSuccess, now: 0)
        // R1 F4: one query per maintenance tick, in Steam's order; published after the last.
        var commands: [UInt8] = []
        for tick in 1...4 {
            send(reader, state(), at: TimeInterval(tick) - 0.5)
            let before = output.writes.count
            reader.maintain(now: TimeInterval(tick))
            commands += output.writes.dropFirst(before).map(\.report).filter { $0.count > 1 && $0[1] != 0x87 }.map { $0[1] }
            #expect(events.raw.isEmpty == (tick < 4))
        }
        #expect(commands == [0x83, 0xF2, 0xAE, 0xAE])
        guard case .attributes(1, let a)? = events.raw.first else { Issue.record("no attributes"); return }
        #expect(a.transport == .bluetooth && a.firmwareBuildTime == 16 && a.boardRevision == 3)
        #expect(a.buildID == "ABCDEF" && a.unitSerial == "UNI" && a.boardSerial == "BD")
        reader.maintain(now: 5)
        #expect(output.writes.filter { $0.report[1] == 0x83 }.count == 1, "once per connection")
    }

    @Test func removingALinkDiscardsItsRemainingAttributeQueries() {
        let events = Events(), output = Output()
        output.replies = [[1, 0x83, 10, 4, 0x10, 0, 0, 0, 9, 3, 0, 0, 0]]
        let reader = MacSteamControllerReader(publish: events.append)
        reader.matched(output.interface(id: 1, product: 0x1303), status: kIOReturnSuccess, now: 0)
        reader.maintain(now: 1)
        reader.maintain(now: 4)    // no input for 3 s: the link is removed
        let queries = output.writes.filter { $0.report.count > 1 && ($0.report[1] == 0x83 || $0.report[1] == 0xF2 || $0.report[1] == 0xAE) }
        #expect(queries.count == 1)
        #expect(!events.raw.contains { if case .attributes = $0 { true } else { false } })
    }

    @Test func threeFailedConfiguresRetireTheLinkUntilTheRetryDelay() {
        let events = Events(), output = Output()
        let reader = MacSteamControllerReader(publish: events.append)
        reader.matched(output.interface(id: 1), status: kIOReturnSuccess, now: 0)
        send(reader, state(), at: 0)
        output.writeStatus = kIOReturnError
        send(reader, state(), at: 0.5)
        reader.maintain(now: 1)
        reader.maintain(now: 2)
        reader.maintain(now: 2.5)
        #expect(events.values.suffix(1) == [.removed(1)])
        send(reader, state(), at: 3)
        #expect(events.values.last == .removed(1), "retry waits a second")
        output.writeStatus = kIOReturnSuccess
        send(reader, state(), at: 3.6)
        #expect(events.values.suffix(2) == [.connected(2), .input(2)])
    }

    private enum Observed: Equatable {
        case connected(UInt64), input(UInt64), removed(UInt64), denied(Bool), restored
        case motion(UInt64, [UInt8]), battery(UInt64, UInt8), attributes, baseline(UInt64)
    }
    private final class Events: @unchecked Sendable {
        // The in-process fixtures drive all reader callbacks synchronously, on one test thread
        // (or with the reader queue held).
        var values: [Observed] = []
        var raw: [MacSteamControllerReader.Event] = []
        func append(_ event: MacSteamControllerReader.Event) {
            switch event {
            case let .connected(id, _): values.append(.connected(id))
            case let .motion(id, samples): values.append(.motion(id, samples.map(\.sensor.rawValue)))
            case let .battery(id, value): values.append(.battery(id, value.percent ?? 0xFF))
            case .attributes: values.append(.attributes); raw.append(event)
            case let .input(id, _): values.append(.input(id))
            case let .baseline(id, _, _): values.append(.baseline(id))
            case let .removed(id): values.append(.removed(id))
            case let .accessDenied(granted): values.append(.denied(granted))
            case .accessRestored: values.append(.restored)
            }
        }
    }
    private final class Output: @unchecked Sendable {
        var writeStatus = kIOReturnSuccess
        var reopenStatus = kIOReturnSuccess
        var reopens = 0
        var writes: [(type: IOHIDReportType, report: [UInt8])] = []
        var replies: [[UInt8]] = []
        /// Link settings writes (lizard/IMU/watchdog).
        var configures: Int { writes.filter { $0.type == kIOHIDReportTypeFeature && $0.report[1] == 0x87 && $0.report[3] == 9 }.count }
        var outputs: [[UInt8]] { writes.filter { $0.type == kIOHIDReportTypeOutput }.map(\.report) }
        func interface(id: UInt, product: Int = 0x1304) -> MacSteamControllerReader.Interface {
            .init(id: id, product: product, reopen: { self.reopens += 1; return self.reopenStatus },
                  write: { type, report in self.writes.append((type, report)); return self.writeStatus },
                  readFeature: { self.replies.isEmpty ? nil : self.replies.removeFirst() })
        }
    }
}
private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ value: String) { lock.withLock { entries.append(value) } }
    var values: [String] { lock.withLock { entries } }
}
private final class ReaderBox: @unchecked Sendable { var reader: MacSteamControllerReader? }
private final class MotionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[MotionSample]] = []
    func append(_ batch: [MotionSample]) { lock.withLock { batches.append(batch) } }
    func take() -> [[MotionSample]] { lock.withLock { defer { batches = [] }; return batches } }
}

@MainActor private final class MotionRecorder: ControllerSink {
    var gyro: [Float] = []
    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery { .accepted }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery { .accepted }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery { .accepted }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery {
        if sample.sensor == .gyroscope { gyro.append(sample.x) }
        return .accepted
    }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
    func releaseHeldInput() -> ControllerDelivery { .accepted }
    func inputCleanupFailed() {}
}
#endif
