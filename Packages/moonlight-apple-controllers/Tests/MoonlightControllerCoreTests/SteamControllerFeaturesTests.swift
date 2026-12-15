import XCTest
@testable import MoonlightControllerCore

final class SteamControllerFeaturesTests: XCTestCase {
    private func put(_ r: inout [UInt8], _ offset: Int, _ value: Int16) {
        let raw = UInt16(bitPattern: value); r[offset] = UInt8(raw & 0xff); r[offset + 1] = UInt8(raw >> 8)
    }

    func testIMUDecodesUnitsAndAxesAtTheSameOffsetsInEveryStateReport() {
        for (id, size) in [(UInt8(0x42), 54), (0x45, 46), (0x47, 46)] {
            var r = [UInt8](repeating: 0, count: size); r[0] = id
            put(&r, 34, 16384); put(&r, 36, -8192); put(&r, 38, 4096)   // accel x, y, z (device)
            put(&r, 40, 16384); put(&r, 42, 1638); put(&r, 44, -32768)  // gyro x, y, z (device)
            let s = r.withUnsafeBufferPointer { SteamControllerIMU.samples($0) }!
            // 16384 counts = 1 g = 9.80665 m/s²; GameStream axes are (x, z, −y).
            XCTAssertEqual(s.accelerometer.x, 9.80665, accuracy: 1e-4)
            XCTAssertEqual(s.accelerometer.y, 9.80665 / 4, accuracy: 1e-4)
            XCTAssertEqual(s.accelerometer.z, 9.80665 / 2, accuracy: 1e-4)
            XCTAssertEqual(s.gyroscope.x, 1000, accuracy: 1e-3)
            XCTAssertEqual(s.gyroscope.y, -2000, accuracy: 1e-3)
            XCTAssertEqual(s.gyroscope.z, -1638 * 2000 / 32768, accuracy: 1e-3)
            XCTAssertEqual(s.accelerometer.sensor, .accelerometer); XCTAssertEqual(s.gyroscope.sensor, .gyroscope)
        }
    }

    func testIMURejectsShortAndForeignReports() {
        for bytes in [[UInt8](repeating: 0, count: 53).with(0, 0x42), [UInt8](repeating: 0, count: 45).with(0, 0x45),
                      [UInt8](repeating: 0, count: 64).with(0, 0x43), []] {
            XCTAssertNil(bytes.withUnsafeBufferPointer { SteamControllerIMU.samples($0) })
        }
    }

    func testRateGateHonoursRequestedPeriodStopAndDedupe() {
        var gate = MotionRateGate()
        let a = MotionSample(sensor: .gyroscope, x: 1, y: 0, z: 0), b = MotionSample(sensor: .gyroscope, x: 2, y: 0, z: 0)
        XCTAssertFalse(gate.admit(a, nowMs: 0), "no request, no samples")
        gate.setRate(.gyroscope, hz: 250) // ceil(1000/250) = 4 ms
        XCTAssertTrue(gate.isActive(.gyroscope)); XCTAssertFalse(gate.isActive(.accelerometer))
        XCTAssertTrue(gate.admit(a, nowMs: 10))
        XCTAssertFalse(gate.admit(b, nowMs: 13), "inside the period")
        XCTAssertTrue(gate.admit(b, nowMs: 14))
        XCTAssertFalse(gate.admit(b, nowMs: 100), "identical sample")
        XCTAssertTrue(gate.deliveredMotion)
        gate.setRate(.gyroscope, hz: 3) // ceil(1000/3) = 334 ms, and the rate change resets dedupe
        XCTAssertTrue(gate.admit(b, nowMs: 101))
        XCTAssertFalse(gate.admit(a, nowMs: 434)); XCTAssertTrue(gate.admit(a, nowMs: 435))
        gate.setRate(.gyroscope, hz: 0)
        XCTAssertFalse(gate.admit(b, nowMs: 10_000)); XCTAssertFalse(gate.isAnyActive)
        XCTAssertFalse(gate.deliveredMotion)
    }

    func testBatteryReportMapsChargeStatesAndClampsPercent() {
        func parse(_ state: UInt8, _ percent: UInt8, size: Int = 15) -> SteamControllerBattery? {
            var r = [UInt8](repeating: 0, count: size); r[0] = 0x43; r[1] = state; r[2] = percent
            return r.withUnsafeBufferPointer { SteamControllerBattery(bytes: $0) }
        }
        XCTAssertEqual(parse(1, 80), .init(state: .discharging, percent: 80))
        XCTAssertEqual(parse(2, 81)?.state, .charging); XCTAssertEqual(parse(3, 81)?.state, .charging)
        XCTAssertEqual(parse(4, 100)?.state, .full); XCTAssertEqual(parse(0, 5)?.state, .unknown)
        XCTAssertEqual(parse(1, 250)?.percent, 100)
        XCTAssertNil(parse(1, 50, size: 14))
    }

    func testHapticReportsRequireExactLengthsAndValidSides() {
        XCTAssertTrue(SteamHapticReport.isValid([0x80] + [UInt8](repeating: 0, count: 9)))
        XCTAssertTrue(SteamHapticReport.isValid([0x85, 0, 0x0c, 0]))
        XCTAssertTrue(SteamHapticReport.isValid([0x84] + [UInt8](repeating: 0, count: 8)))
        XCTAssertFalse(SteamHapticReport.isValid([0x85, 0, 0x0c]), "short script")
        XCTAssertFalse(SteamHapticReport.isValid([0x82, 3, 1, 0]), "side 3")
        XCTAssertFalse(SteamHapticReport.isValid([0x86, 0, 0, 0]))
        XCTAssertEqual(SteamHapticReport.stopKey(SteamHapticReport.rumbleReport(low: 0, high: 0)), 0x80)
        XCTAssertNil(SteamHapticReport.stopKey(SteamHapticReport.rumbleReport(low: 1, high: 0)))
        XCTAssertEqual(SteamHapticReport.stopKey([0x81, 1, 0, 0, 5, 0, 9, 0]), 0x8101)
        XCTAssertEqual(SteamHapticReport.stopKey([0x82, 2, 0, 0]), 0x8202)
        XCTAssertEqual(SteamHapticReport.rumbleReport(low: 0x1234, high: 0xABCD), [0x80, 0, 0, 0, 0x34, 0x12, 0, 0xCD, 0xAB, 0])
        XCTAssertEqual(SteamHapticReport.stopAll.count, 5)
    }

    func testOutputQueueCoalescesRumbleAndStopsAndNeverEvictsStopsOrSettings() {
        var q = SteamControllerOutputQueue()
        q.haptic(SteamHapticReport.rumbleReport(low: 1, high: 1), nowMs: 0)
        q.haptic(SteamHapticReport.rumbleReport(low: 2, high: 2), nowMs: 0)
        XCTAssertEqual(q.outputs.map(\.data), [SteamHapticReport.rumbleReport(low: 2, high: 2)], "latest 0x80 wins")
        q.haptic([0x82, 0, 0, 0], nowMs: 0); q.haptic([0x82, 0, 0, 0], nowMs: 0)
        XCTAssertEqual(q.outputs.filter { $0.data == [0x82, 0, 0, 0] }.count, 1, "duplicate stop coalesced")
        q.settings(SteamControllerSettings.feature(0x87, length: 3, payload: [76, 1, 0]), nowMs: 0)
        for i in 0..<64 { q.haptic([0x85, 0, UInt8(i % 20 + 1), 0], nowMs: 0) }
        XCTAssertEqual(q.outputs.count, SteamControllerOutputQueue.maxOutputs)
        XCTAssertTrue(q.outputs.contains { $0.data == [0x82, 0, 0, 0] })
        XCTAssertTrue(q.outputs.contains { $0.isSettings })
        XCTAssertFalse(q.haptic([0x85, 0, 1], nowMs: 0), "invalid report is not queued")
        for i in 0..<20 { q.settings(SteamControllerSettings.feature(0x87, length: 3, payload: [UInt8(60 + i), 0, 0]), nowMs: 0) }
        XCTAssertEqual(q.outputs.filter(\.isSettings).count, SteamControllerOutputQueue.maxSettings)
        XCTAssertEqual(q.outputs.filter(\.isSettings).last?.data[3], 79, "newest settings kept, oldest evicted")
    }

    func testOutputQueueDrainsOneAtATimeBacksOffAndRetiresAfterThreeFailures() throws {
        var q = SteamControllerOutputQueue()
        q.haptic([0x85, 0, 0x0c, 0], nowMs: 0)
        q.haptic(SteamHapticReport.rumbleReport(low: 0, high: 0), nowMs: 0)
        let first = try XCTUnwrap(q.next(nowMs: 0))
        XCTAssertNil(q.next(nowMs: 0), "one write in flight")
        XCTAssertEqual(q.finished(first, success: false, nowMs: 0), .failed)
        XCTAssertFalse(q.outputs.contains(first), "failed effect is not replayed")
        XCTAssertNil(q.next(nowMs: 39)); let stop = try XCTUnwrap(q.next(nowMs: 40))
        XCTAssertEqual(q.finished(stop, success: false, nowMs: 40), .failed)
        XCTAssertTrue(q.outputs.contains(stop), "failed stop is retained")
        XCTAssertNil(q.next(nowMs: 119)); let again = try XCTUnwrap(q.next(nowMs: 120))
        XCTAssertEqual(again, stop)
        XCTAssertEqual(q.finished(again, success: false, nowMs: 120), .failed, "same stop is one strike")
        XCTAssertTrue(q.recordFailure(), "third distinct failure retires the link")
    }

    func testRumbleHoldRefreshesThenStops() throws {
        var q = SteamControllerOutputQueue(rumbleHoldMs: 100)
        let on = SteamHapticReport.rumbleReport(low: 100, high: 0)
        q.haptic(on, nowMs: 0)
        var writes: [[UInt8]] = []
        for t in stride(from: UInt64(0), through: 200, by: 10) {
            if let out = q.next(nowMs: t) { writes.append(out.data); _ = q.finished(out, success: true, nowMs: t) }
        }
        XCTAssertEqual(writes.first, on)
        XCTAssertEqual(writes.last, SteamHapticReport.rumbleReport(low: 0, high: 0))
        XCTAssertEqual(writes.filter { $0 == on }.count, 3, "initial plus refreshes at 40 and 80 ms")
        XCTAssertNil(q.nextDueMs)
    }

    func testLinkSettingsEnableRawIMUOnlyWhileActiveWithMotion() {
        XCTAssertEqual(Array(SteamControllerSettings.link(active: true, motion: true).prefix(12)), [1, 0x87, 9, 9, 0, 0, 48, 0x18, 0, 71, 0, 0])
        XCTAssertEqual(Array(SteamControllerSettings.link(active: true, motion: false).prefix(12)), [1, 0x87, 9, 9, 0, 0, 48, 0, 0, 71, 0, 0])
        XCTAssertEqual(Array(SteamControllerSettings.link(active: false, motion: true).prefix(12)), [1, 0x87, 9, 9, 1, 0, 48, 0, 0, 71, 0, 0])
        XCTAssertEqual(SteamControllerSettings.link(active: true, motion: true).count, 64)
    }

    func testHostSettingsFilterReservedIdsAndReassertAfterDefaults() throws {
        let frames = try XCTUnwrap(SteamControllerSettings.hostWrite(command: 0x87, triples: [9, 1, 0, 76, 3, 0, 52, 0xff, 0xff, 30, 2, 1], motion: true))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(Array(frames[0].prefix(9)), [1, 0x87, 6, 76, 3, 0, 30, 2, 1])
        XCTAssertEqual(SteamControllerSettings.hostWrite(command: 0x87, triples: [48, 0, 0, 71, 1, 0], motion: true)?.count, 0)
        let reset = try XCTUnwrap(SteamControllerSettings.hostWrite(command: 0x8E, triples: [], motion: true))
        XCTAssertEqual(reset, [SteamControllerSettings.feature(0x8E, length: 0), SteamControllerSettings.link(active: true, motion: true)])
        XCTAssertNil(SteamControllerSettings.hostWrite(command: 0x8E, triples: [1, 0, 0], motion: true))
        XCTAssertNil(SteamControllerSettings.hostWrite(command: 0x87, triples: [], motion: true))
        XCTAssertNil(SteamControllerSettings.hostWrite(command: 0x87, triples: [1, 0], motion: true))
        XCTAssertNil(SteamControllerSettings.hostWrite(command: 0x8F, triples: [], motion: true))
    }

    func testAttributeRepliesParseWithStrictPresence() {
        var a = SteamControllerAttributes(transport: .puck)
        XCTAssertTrue(a.isEmpty)
        XCTAssertEqual(SteamControllerSettings.replyPayload([1, 0x83, 10, 4, 1, 0, 0, 0, 9, 7, 0, 0, 0, 99], command: 0x83),
                       [4, 1, 0, 0, 0, 9, 7, 0, 0, 0])
        XCTAssertNil(SteamControllerSettings.replyPayload([1, 0xF2, 1, 0], command: 0x83))
        a.parseAttributeValues([4, 1, 0, 0, 0, 9, 7, 0, 0, 0, 1, 5, 5, 5, 5, 2, 0xff, 0, 0, 0, 3])
        XCTAssertEqual(a.firmwareBuildTime, 1); XCTAssertEqual(a.boardRevision, 7); XCTAssertEqual(a.capabilities, 0xff)
        XCTAssertNil(a.bootloaderBuildTime); XCTAssertNil(a.radioFirmwareBuildTime)
        var info: [UInt8] = [0, 9, 9, 9, 9, 8, 8, 8, 8] + Array("BUILD\u{01}ID".utf8) + [UInt8](repeating: 0, count: 8)
        info += Array("UNIT-SERIAL-0123456".utf8.prefix(16))
        a.parseDeviceInfo(info)
        XCTAssertEqual(a.buildID, "BUILD?ID")
        XCTAssertEqual(a.firmwareBuildTime, 1, "attribute value wins over device info")
        XCTAssertEqual(a.unitSerial, "UNIT-SERIAL-012", "15 characters at most")
        a.parseStringAttribute([0] + Array("BOARD".utf8)); a.parseStringAttribute([1, 0])
        XCTAssertEqual(a.boardSerial, "BOARD"); XCTAssertEqual(a.unitSerial, "UNIT-SERIAL-012")
        XCTAssertEqual(SteamControllerAttributes.queries.map { Array($0.frame.prefix(4)) },
                       [[1, 0x83, 0, 0], [1, 0xF2, 1, 0], [1, 0xAE, 0x15, 1], [1, 0xAE, 0x15, 0]])
    }
}

private extension Array where Element == UInt8 {
    func with(_ index: Int, _ value: UInt8) -> Self { var copy = self; copy[index] = value; return copy }
}

final class GameControllerSensorsTests: XCTestCase {
    func testGyroAndAccelerationUseSDLAxesAndGameStreamUnits() {
        let gyro = GameControllerSensors.gyroscope(x: .pi, y: .pi / 2, z: -.pi)
        XCTAssertEqual(gyro.x, 180, accuracy: 1e-3); XCTAssertEqual(gyro.y, -180, accuracy: 1e-3); XCTAssertEqual(gyro.z, -90, accuracy: 1e-3)
        let accel = GameControllerSensors.accelerometer(x: 0.5, y: -1, z: 0)
        XCTAssertEqual(accel.x, -4.903325, accuracy: 1e-5); XCTAssertEqual(accel.y, 9.80665, accuracy: 1e-5); XCTAssertEqual(accel.z, 0)
        XCTAssertEqual(gyro.sensor, .gyroscope); XCTAssertEqual(accel.sensor, .accelerometer)
    }

    func testBatteryLevelAndStateMapToGameStream() {
        XCTAssertEqual(GameControllerSensors.battery(level: 0.426, stateRawValue: 0), .init(state: .discharging, percent: 43))
        XCTAssertEqual(GameControllerSensors.battery(level: 1, stateRawValue: 1).state, .charging)
        XCTAssertEqual(GameControllerSensors.battery(level: 1, stateRawValue: 2).state, .full)
        XCTAssertEqual(GameControllerSensors.battery(level: 2, stateRawValue: 0), .init(state: .discharging, percent: 100))
        // QA F6 / R1 F2: no reading stays unknown (0xFF on the wire); a real discharged zero stays 0.
        XCTAssertEqual(GameControllerSensors.battery(level: 0, stateRawValue: -1), .init(state: .unknown, percent: nil))
        XCTAssertEqual(GameControllerSensors.battery(level: 0.5, stateRawValue: -1).percent, nil)
        XCTAssertEqual(GameControllerSensors.battery(level: .nan, stateRawValue: 0).percent, nil)
        XCTAssertEqual(GameControllerSensors.battery(level: -1, stateRawValue: 1).percent, nil)
        XCTAssertEqual(GameControllerSensors.battery(level: 0, stateRawValue: 0), .init(state: .discharging, percent: 0))
    }

    // R2-3: removal, replacement and takeover restore exactly the instance this route turned on.
    func testManualSensorOwnershipReleasesOnlyTheActivatedInstance() {
        final class Sensor {}
        let old = Sensor(), replacement = Sensor(), other = Sensor()
        var owned = ManualSensorOwnership<Sensor>()
        owned.activated(old, index: 0)
        owned.activated(other, index: 1)
        XCTAssertFalse(owned.release(replacement, index: 0), "a replacement at the same index was never activated here")
        XCTAssertTrue(owned.removeOwner(index: 0) === old, "the leaving controller's sensors are restored")
        XCTAssertNil(owned.removeOwner(index: 0), "no stale owner remains for the reused index")
        XCTAssertFalse(owned.release(old, index: 0))
        XCTAssertTrue(owned.release(other, index: 1))
        owned.activated(replacement, index: 0)
        XCTAssertTrue(owned.releaseAll().first === replacement)
        XCTAssertTrue(owned.releaseAll().isEmpty)
    }
}
