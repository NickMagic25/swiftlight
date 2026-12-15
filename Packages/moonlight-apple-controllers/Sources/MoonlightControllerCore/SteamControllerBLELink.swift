import Foundation

/// The GATT operations a native Bluetooth LE 2026 Steam Controller link performs, following
/// SDL's iOS backend (libsdl-org/SDL 9a8de4ad52eb405b8a42fb15ed78b64d435c37e0,
/// src/hidapi/ios/hid.m): Valve service 100F6C32, input characteristics 6C7A (0x45) and
/// 6C7C (0x47), feature report characteristic 6C34 and output characteristic
/// 100F6C(id + 0x35). Bytes never include the HID report ID. Each call's completion is
/// delivered back to the link on the owner's serial queue.
public protocol SteamControllerGATT: AnyObject {
    /// Write-with-response of a feature-1 frame (without the ID byte) → `featureWritten`.
    func writeFeature(_ bytes: [UInt8])
    /// Read of the feature characteristic → `featureRead`.
    func readFeature()
    /// Write-with-response to an output report's characteristic → `outputWritten`.
    /// Returns false when the controller exposes no characteristic for this report.
    func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool
}

/// What a link publishes, in order, on its owner's queue. `UInt64` is the link's connection ID.
/// The owner maps these to its own source or session events; nothing here is logged.
public enum SteamControllerLinkEvent: Equatable, Sendable {
    /// The first input report arrived: the pairing was accepted. Published once, before the first input.
    case connected(UInt64, transport: SteamControllerAttributes.Transport, reportsBattery: Bool)
    case input(UInt64, SteamControllerReport)
    /// The current report, published on `resumeInput(epoch:)` even if unchanged.
    case baseline(UInt64, SteamControllerReport, epoch: UInt64)
    /// Samples admitted by the host's requested rates.
    case motion(UInt64, [MotionSample])
    case battery(UInt64, SteamControllerBattery)
    /// Read once per connection. Never log these values.
    case attributes(UInt64, SteamControllerAttributes)
}

/// One connected BLE controller. Confined to its owner's serial queue. One GATT operation
/// is in flight at a time: link settings (connect and every second), then the attribute
/// queries once, then the bounded output queue.
public final class SteamControllerBLELink {
    public enum Status: Equatable, Sendable { case active, retire, stale }
    private enum Operation {
        case configure
        case attributeWrite(Int), attributeRead(Int)
        case output(SteamControllerOutputQueue.Output)
    }

    public let connectionID: UInt64
    private weak var gatt: (any SteamControllerGATT)?
    private let publish: (SteamControllerLinkEvent) -> Void
    private let offersMotion: Bool
    private let reportsBattery: Bool
    private var output = SteamControllerOutputQueue()
    private var motion = MotionRateGate()
    private var inFlight: Operation?
    private var lastReport: SteamControllerReport?
    private var lastBattery: SteamControllerBattery?
    private var lastInput: TimeInterval
    private var keepAliveDue: TimeInterval?
    private var attributesQueried = false
    private var configuredOnce = false
    private var attributes: SteamControllerAttributes
    private var retired = false

    public init(connectionID: UInt64, gatt: any SteamControllerGATT, offersMotion: Bool = true, reportsBattery: Bool = false, now: TimeInterval,
         publish: @escaping (SteamControllerLinkEvent) -> Void) {
        self.connectionID = connectionID
        self.gatt = gatt
        self.offersMotion = offersMotion
        self.reportsBattery = reportsBattery
        self.publish = publish
        lastInput = now
        attributes = SteamControllerAttributes(transport: .bluetooth)
    }

    private static func milliseconds(_ now: TimeInterval) -> UInt64 { UInt64(max(0, now) * 1000) }

    /// A notification from an input characteristic; `payload` excludes the report ID.
    public func notified(reportID: UInt8, payload: [UInt8], now: TimeInterval) {
        guard !retired else { return }
        let bytes = [reportID] + payload
        if reportID == SteamControllerBattery.reportID {
            // Optional battery characteristic: cached until the controller is connected (as the Mac reader).
            guard reportsBattery, let battery = bytes.withUnsafeBufferPointer(SteamControllerBattery.init(bytes:)), battery != lastBattery else { return }
            lastBattery = battery
            if lastReport != nil { publish(.battery(connectionID, battery)) }
            return
        }
        guard let report = bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)) else { return }
        lastInput = now
        let first = lastReport == nil
        let changed = report != lastReport
        lastReport = report
        if first {
            // The first notification is the only sign the pairing was accepted (SDL L795-L805).
            publish(.connected(connectionID, transport: .bluetooth, reportsBattery: reportsBattery))
            keepAliveDue = now
        }
        if changed { publish(.input(connectionID, report)) }
        if first, let lastBattery { publish(.battery(connectionID, lastBattery)) }
        if offersMotion, motion.isAnyActive, let samples = bytes.withUnsafeBufferPointer(SteamControllerIMU.samples) {
            let ms = Self.milliseconds(now)
            let admitted = [samples.accelerometer, samples.gyroscope].filter { motion.admit($0, nowMs: ms) }
            if !admitted.isEmpty { publish(.motion(connectionID, admitted)) }
        }
        _ = service(now: now)
    }

    public func setMotionRate(_ sensor: MotionSensor, hz: UInt16) { motion.setRate(sensor, hz: hz) }
    /// Input resumed: publish the current report as the resume baseline (even if unchanged)
    /// and send the next sample of each sensor even if unchanged.
    public func resumeInput(epoch: UInt64) {
        guard !retired else { return }
        motion.resetSamples()
        if let lastReport { publish(.baseline(connectionID, lastReport, epoch: epoch)) }
    }

    public func rumble(low: UInt16, high: UInt16, now: TimeInterval) -> Status {
        haptic(SteamHapticReport.rumbleReport(low: low, high: high), now: now)
    }

    public func haptic(_ report: [UInt8], now: TimeInterval) -> Status {
        guard !retired, lastReport != nil, output.haptic(report, nowMs: Self.milliseconds(now)) else { return status }
        return service(now: now)
    }

    /// Bluetooth LE takes the host's settings writes (Vibepollo 0x5505) minus the reserved ids.
    public func hostSettings(command: UInt8, triples: [UInt8], now: TimeInterval) -> Status {
        guard !retired, lastReport != nil,
              let frames = SteamControllerSettings.hostWrite(command: command, triples: triples, motion: offersMotion) else { return status }
        for frame in frames { output.settings(frame, nowMs: Self.milliseconds(now)) }
        return service(now: now)
    }

    public func featureWritten(success: Bool, now: TimeInterval) -> Status {
        switch inFlight {
        case .configure:
            inFlight = nil
            if success { output.recordSuccess(); configuredOnce = true } else if output.recordFailure() { return retire() }
            keepAliveDue = now + 1
        case .attributeWrite(let index):
            if success { inFlight = .attributeRead(index); gatt?.readFeature(); return status }
            inFlight = nil; attributeStep(after: index)
        case .output(let pending):
            inFlight = nil
            if output.finished(pending, success: success, nowMs: Self.milliseconds(now)) == .retire { return retire() }
        default: return status // A completion for nothing in flight (a stale callback) is ignored.
        }
        return service(now: now)
    }

    public func featureRead(_ bytes: [UInt8]?, now: TimeInterval) -> Status {
        guard case .attributeRead(let index) = inFlight else { return status }
        inFlight = nil
        if var reply = bytes, !reply.isEmpty {
            // SDL accepts a reply with or without the report ID (hid.m L683-L697).
            if reply[0] != SteamControllerSettings.featureReportID { reply.insert(SteamControllerSettings.featureReportID, at: 0) }
            let query = SteamControllerAttributes.queries[index]
            if let payload = SteamControllerSettings.replyPayload(reply, command: query.command) {
                switch index {
                case 0: attributes.parseAttributeValues(payload)
                case 1: attributes.parseDeviceInfo(payload)
                default: attributes.parseStringAttribute(payload)
                }
            }
        }
        attributeStep(after: index)
        return service(now: now)
    }

    public func outputWritten(success: Bool, now: TimeInterval) -> Status {
        guard case .output(let pending) = inFlight else { return status }
        inFlight = nil
        if output.finished(pending, success: success, nowMs: Self.milliseconds(now)) == .retire { return retire() }
        return service(now: now)
    }

    /// Called about every 40 ms by the owner: keep-alive, rumble refresh and staleness.
    public func tick(now: TimeInterval) -> Status {
        guard !retired else { return status }
        if lastReport != nil, now - lastInput >= 3 { retired = true; return .stale }
        return service(now: now)
    }

    /// Capture end: stop every haptic engine, then lizard mode back on (fire and forget).
    /// Returns the number of writes issued, so the owner can wait for them before disconnecting.
    @discardableResult public func restore() -> Int {
        guard !retired, lastReport != nil, let gatt else { retired = true; return 0 }
        retired = true
        var writes = 0
        for report in SteamHapticReport.stopAll where gatt.writeOutput(reportID: report[0], Array(report.dropFirst())) { writes += 1 }
        gatt.writeFeature(Array(SteamControllerSettings.link(active: false, motion: offersMotion).dropFirst()))
        return writes + 1
    }

    private var status: Status { retired ? .retire : .active }

    private func retire() -> Status {
        retired = true
        return .retire
    }

    private func attributeStep(after index: Int) {
        let next = index + 1
        if next < SteamControllerAttributes.queries.count {
            inFlight = .attributeWrite(next)
            gatt?.writeFeature(Array(SteamControllerAttributes.queries[next].frame.dropFirst()))
        } else if !attributes.isEmpty {
            publish(.attributes(connectionID, attributes))
        }
    }

    private func service(now: TimeInterval) -> Status {
        guard !retired, inFlight == nil, let gatt, lastReport != nil else { return status }
        if let due = keepAliveDue, now >= due {
            inFlight = .configure
            gatt.writeFeature(Array(SteamControllerSettings.link(active: true, motion: offersMotion).dropFirst()))
            return status
        }
        // Once per connection, after the first successful settings write (as moonlight-qt).
        if !attributesQueried, configuredOnce {
            attributesQueried = true
            inFlight = .attributeWrite(0)
            gatt.writeFeature(Array(SteamControllerAttributes.queries[0].frame.dropFirst()))
            return status
        }
        guard let next = output.next(nowMs: Self.milliseconds(now)) else { return status }
        inFlight = .output(next)
        if next.isSettings {
            gatt.writeFeature(Array(next.data.dropFirst()))
        } else if !gatt.writeOutput(reportID: next.data[0], Array(next.data.dropFirst())) {
            // No characteristic for this report on this firmware: drop it as a failed write.
            inFlight = nil
            if output.finished(next, success: false, nowMs: Self.milliseconds(now)) == .retire { return retire() }
        }
        return status
    }
}
