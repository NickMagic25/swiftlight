#if os(macOS)
import Foundation
import IOKit.hid
import MoonlightControllerCore

/// One serial queue owns the IOHID manager, its interfaces, and all input and output for this capture.
public final class MacSteamControllerReader: NativeSteamControllerSource, @unchecked Sendable {
    public typealias Event = NativeSteamControllerEvent

    /// The manager's retained device object uniquely identifies a HID interface until removal.
    public struct Interface {
        let id: UInt
        let product: Int
        let reopen: () -> IOReturn
        let write: (IOHIDReportType, [UInt8]) -> IOReturn
        /// GET_REPORT of feature 1, ID byte first, or nil on failure.
        let readFeature: () -> [UInt8]?

        public init(id: UInt, product: Int, reopen: @escaping () -> IOReturn,
             write: @escaping (IOHIDReportType, [UInt8]) -> IOReturn,
             readFeature: @escaping () -> [UInt8]? = { nil }) {
            self.id = id
            self.product = product
            self.reopen = reopen
            self.write = write
            self.readFeature = readFeature
        }

        public var transport: SteamControllerAttributes.Transport {
            switch product {
            case 0x1303: .bluetooth
            case 0x1304: .puck
            default: .usb
            }
        }

        public init(device: IOHIDDevice) {
            id = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
            product = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
            reopen = { IOHIDDeviceOpen(device, 0) }
            write = { type, report in
                IOHIDDeviceSetReport(device, type, CFIndex(report[0]), report, report.count)
            }
            readFeature = {
                var buffer = [UInt8](repeating: 0, count: SteamControllerSettings.featureReportSize + 1)
                buffer[0] = SteamControllerSettings.featureReportID
                var length = CFIndex(buffer.count)
                guard IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(SteamControllerSettings.featureReportID),
                                           &buffer, &length) == kIOReturnSuccess, length > 0 else { return nil }
                return Array(buffer.prefix(length))
            }
        }
    }

    private struct Link {
        let connectionID: UInt64
        let interface: Interface
        var output = SteamControllerOutputQueue()
        var motion = MotionRateGate()
        var configured: Bool
        /// Attribute queries run one per maintenance tick, in Steam's order, so a connection
        /// never blocks the HID queue for all of them at once (R1 F4).
        var attributes: SteamControllerAttributes?
        var nextAttributeQuery = 0
        var lastReport: SteamControllerReport?
        var lastBattery: SteamControllerBattery?
        var lastSeen: TimeInterval
    }
    /// Every reader runs on this queue, so their work never interleaves: an old capture's
    /// restoration writes and cancel are enqueued before a replacement's start. The old HID
    /// manager can still be open (not seized) while the new one opens, until its cancel
    /// handler runs; neither seizes the devices, and the old one publishes nothing after stop.
    public static let queue = DispatchQueue(label: "moonlight-apple-controllers.steam-hid")
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    private let publish: @Sendable (Event) -> Void
    private let canMonitorInput: () -> Bool
    private let diagnostics: @Sendable (ControllerDiagnostic) -> Void
    private var interfaces: [UInt: Interface] = [:]
    private var denied: Set<UInt> = []
    private var warnedAccess: Bool?
    private var nextAccessRetry = -TimeInterval.infinity
    private var nextConnectionID: UInt64 = 0
    private var links: [UInt: Link] = [:]
    private var timer: DispatchSourceTimer?
    private var outputTimer: DispatchSourceTimer?
    private var retryAfter: [UInt: TimeInterval] = [:]
    private var stopped = false
    /// Waiting for the manager's cancellation (the end of all of its callbacks).
    private var stopCompletions: [@Sendable () -> Void] = []
    private var cancelled = false
    private var started = false
    /// The raw IMU is enabled while captured and motion samples are offered to the host.
    private let offersMotion: Bool
    private let clock: () -> TimeInterval

    public init(canMonitorInput: @escaping () -> Bool = { MacSteamControllerAccess.authorized },
         diagnostics: @escaping @Sendable (ControllerDiagnostic) -> Void = { _ in },
         offersMotion: Bool = true,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         publish: @escaping @Sendable (Event) -> Void) {
        self.canMonitorInput = canMonitorInput
        self.diagnostics = diagnostics
        self.offersMotion = offersMotion
        self.clock = clock
        self.publish = publish
    }

    private static func milliseconds(_ now: TimeInterval) -> UInt64 { UInt64(max(0, now) * 1000) }

    public func start() { Self.queue.async { [self] in startOnQueue() } }

    private func startOnQueue() {
        guard !stopped, !started else { return }
        started = true
        let matches: [[String: Int]] = MacSteamControllerAccess.productIDs.map { product in
            // A puck exposes four controller interfaces (usage 1) and a separate receiver
            // interface (usage 2). The primary usage of a controller interface can be a mouse.
            [kIOHIDVendorIDKey: MacSteamControllerAccess.vendorID, kIOHIDProductIDKey: product,
             kIOHIDDeviceUsagePageKey: 0xff00, kIOHIDDeviceUsageKey: 1]
        }
        let owner = Unmanaged.passRetained(self)
        let context = owner.toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, status, _, device in
            guard let context else { return }
            let reader = Unmanaged<MacSteamControllerReader>.fromOpaque(context).takeUnretainedValue()
            reader.matched(Interface(device: device), status: status, now: ProcessInfo.processInfo.systemUptime)
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, sender, _, reportID, bytes, length in
            guard result == kIOReturnSuccess, let context, let sender, length > 0 else { return }
            let reader = Unmanaged<MacSteamControllerReader>.fromOpaque(context).takeUnretainedValue()
            reader.receive(id: UInt(bitPattern: sender), reportID: reportID,
                           bytes: UnsafeBufferPointer(start: bytes, count: length), now: ProcessInfo.processInfo.systemUptime)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let reader = Unmanaged<MacSteamControllerReader>.fromOpaque(context).takeUnretainedValue()
            reader.detached(id: UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque()))
        }, context)
        IOHIDManagerSetDispatchQueue(manager, Self.queue)
        IOHIDManagerSetCancelHandler(manager) {
            // No manager callback runs after this one; the reader is released here.
            let reader = owner.takeRetainedValue()
            _ = IOHIDManagerClose(reader.manager, 0)
            reader.finishStop()
        }
        let status = IOHIDManagerOpen(manager, 0)
        if status != kIOReturnSuccess {
            diagnostics(.hidOpenFailed(status: status))
            if Self.isPermissionError(status) { reportDenied() }
        }
        // Opening before matching retains the individual open status for devices already
        // attached. If enumeration happens first, activation may report success for a
        // device whose open failed and the manager only returns an aggregate error.
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerActivate(manager)
        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.maintain(now: ProcessInfo.processInfo.systemUptime) }
        self.timer = timer
        timer.resume()
    }

    private func outputTimerSource() -> DispatchSourceTimer {
        if let outputTimer { return outputTimer }
        let source = DispatchSource.makeTimerSource(queue: Self.queue)
        source.setEventHandler { [weak self] in guard let self else { return }; service(now: clock()) }
        source.schedule(deadline: .distantFuture)
        source.resume()
        outputTimer = source
        return source
    }

    public func stop(completion: @escaping @Sendable () -> Void) {
        Self.queue.async { [self] in
            stopCompletions.append(completion)
            if cancelled { return finishStop() }
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            outputTimer?.cancel()
            outputTimer = nil
            for id in Array(links.keys) { removeLink(id, restore: true) }
            interfaces.removeAll()
            denied.removeAll()
            // A manager never started has no cancellation callback to wait for.
            if started { IOHIDManagerCancel(manager) } else { finishStop() }
        }
    }

    /// On the queue, after the restoration writes and the manager's last callback.
    private func finishStop() {
        cancelled = true
        let completions = stopCompletions
        stopCompletions = []
        for completion in completions { completion() }
    }

    public func rumble(id: UInt64, low: UInt16, high: UInt16) {
        Self.queue.async { [self] in
            let key = stopped ? nil : links.first(where: { $0.value.connectionID == id })?.key
            diagnostics(.nativeRumbleRouted(connection: id, delivered: key != nil))
            guard let key else { return }
            let now = clock()
            links[key]?.output.haptic(SteamHapticReport.rumbleReport(low: low, high: high), nowMs: Self.milliseconds(now))
            service(now: now)
        }
    }

    /// A Vibepollo native haptic report (0x80...0x85, exact length). Invalid reports are dropped.
    public func haptic(id: UInt64, report: [UInt8]) {
        Self.queue.async { [self] in
            guard !stopped, let key = links.first(where: { $0.value.connectionID == id })?.key else { return }
            let now = clock()
            if links[key]?.output.haptic(report, nowMs: Self.milliseconds(now)) == true { service(now: now) }
        }
    }

    /// A Vibepollo settings write. Applied only to Bluetooth LE links, minus the reserved ids.
    public func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) {
        Self.queue.async { [self] in
            guard !stopped, let key = links.first(where: { $0.value.connectionID == id })?.key,
                  links[key]?.interface.transport == .bluetooth,
                  let frames = SteamControllerSettings.hostWrite(command: command, triples: triples, motion: offersMotion)
            else { return }
            let now = clock()
            for frame in frames { links[key]?.output.settings(frame, nowMs: Self.milliseconds(now)) }
            service(now: now)
        }
    }

    public func resumeInput(epoch: UInt64) {
        Self.queue.async { [self] in
            guard !stopped else { return }
            for key in links.keys.sorted() {
                links[key]?.motion.resetSamples()
                if let link = links[key], let report = link.lastReport { publish(.baseline(link.connectionID, report, epoch: epoch)) }
            }
        }
    }

    public func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) {
        Self.queue.async { [self] in
            guard !stopped, let key = links.first(where: { $0.value.connectionID == id })?.key else { return }
            links[key]?.motion.setRate(sensor, hz: hz)
        }
    }

    /// Writes due outputs, one per link per pass, then arms the timer for the next due time.
    private func service(now: TimeInterval) {
        guard !stopped else { return }
        let nowMs = Self.milliseconds(now)
        var progressed = true
        while progressed {
            progressed = false
            for key in Array(links.keys) {
                guard var link = links[key], let output = link.output.next(nowMs: nowMs) else { continue }
                let type = output.isSettings ? kIOHIDReportTypeFeature : kIOHIDReportTypeOutput
                let status = link.interface.write(type, output.data)
                if !output.isSettings, output.data[0] == SteamHapticReport.rumble {
                    diagnostics(.nativeRumbleWritten(connection: link.connectionID, nonzero: output.data.dropFirst().contains { $0 != 0 }, status: status))
                }
                let outcome = link.output.finished(output, success: status == kIOReturnSuccess, nowMs: nowMs)
                links[key] = link
                if outcome == .retire { retire(key, now: now) } else { progressed = true }
            }
        }
        guard let source = outputTimer ?? (links.values.contains { $0.output.nextDueMs != nil } ? outputTimerSource() : nil) else { return }
        if let due = links.values.compactMap({ $0.output.nextDueMs }).min() {
            source.schedule(deadline: .now() + .milliseconds(Int(due > nowMs ? due - nowMs : 0)))
        } else {
            source.schedule(deadline: .distantFuture)
        }
    }

    /// Repeated write failures retire a link; it may reconnect after a second.
    private func retire(_ key: UInt, now: TimeInterval) {
        diagnostics(.outputRetired)
        retryAfter[key] = now + 1
        removeLink(key, restore: false)
    }

    private static func isPermissionError(_ status: IOReturn) -> Bool {
        status == kIOReturnNotPermitted || status == kIOReturnNotPrivileged
    }

    private func reportDenied() {
        let granted = canMonitorInput()
        if warnedAccess != granted {
            warnedAccess = granted
            diagnostics(.hidAccessDenied(inputMonitoringGranted: granted))
            publish(.accessDenied(inputMonitoringGranted: granted))
        }
    }

    private func clearDenial(id: UInt) {
        if denied.remove(id) != nil, denied.isEmpty, warnedAccess != nil {
            warnedAccess = nil
            publish(.accessRestored)
        }
    }

    public func matched(_ interface: Interface, status: IOReturn, now: TimeInterval) {
        guard !stopped else { return }
        interfaces[interface.id] = interface
        if Self.isPermissionError(status) {
            denied.insert(interface.id)
            reportDenied()
        } else if status == kIOReturnSuccess {
            clearDenial(id: interface.id)
            // Cable and BLE enumeration represent a physical controller. A receiver has four
            // potential player interfaces, so only its wireless status or actual state claims one.
            if interface.product == 0x1302 || interface.product == 0x1303 { connect(interface, now: now) }
        }
    }

    public func detached(id: UInt) {
        interfaces.removeValue(forKey: id)
        clearDenial(id: id)
        removeLink(id, restore: false)
    }

    public func receive(id: UInt, reportID: UInt32, bytes: UnsafeBufferPointer<UInt8>, now: TimeInterval) {
        guard !stopped, bytes.first.map(UInt32.init) == reportID, let interface = interfaces[id] else { return }
        if reportID == 0x46 || reportID == 0x79 {
            guard bytes.count >= 2 else { return }
            if bytes[1] == 1 { removeLink(id, restore: false) }
            if bytes[1] == 2 { connect(interface, now: now) }
            return
        }
        if reportID == 0x43 {
            // Cached before the first state report too; that report publishes it after the connection.
            guard let battery = SteamControllerBattery(bytes: bytes), var link = links[id], link.lastBattery != battery else { return }
            link.lastBattery = battery
            links[id] = link
            if link.lastReport != nil { publish(.battery(link.connectionID, battery)) }
            return
        }
        guard let report = SteamControllerReport(bytes: bytes) else { return }
        clearDenial(id: id)
        connect(interface, now: now)
        guard var link = links[id] else { return }
        let first = link.lastReport == nil
        let changed = report != link.lastReport
        link.lastReport = report
        link.lastSeen = now
        var admitted: [MotionSample] = []
        if offersMotion, link.motion.isAnyActive, let samples = SteamControllerIMU.samples(bytes) {
            let nowMs = Self.milliseconds(now)
            for sample in [samples.accelerometer, samples.gyroscope] where link.motion.admit(sample, nowMs: nowMs) {
                admitted.append(sample)
            }
        }
        links[id] = link
        if first { publish(.connected(link.connectionID, NativeSteamControllerLink(transport: interface.transport))) }
        if changed { publish(.input(link.connectionID, report)) }
        if !admitted.isEmpty { publish(.motion(link.connectionID, admitted)) }
        if let battery = link.lastBattery, first { publish(.battery(link.connectionID, battery)) }
    }

    private func connect(_ interface: Interface, now: TimeInterval) {
        guard links[interface.id] == nil, now >= retryAfter[interface.id] ?? -.infinity else { return }
        retryAfter[interface.id] = nil
        // A valid input report identifies the controller even if its separate settings
        // write fails. Retry desktop-mode suppression at the maintenance interval.
        let configured = configure(interface, active: true)
        if !configured { diagnostics(.configureFailed) }
        nextConnectionID &+= 1
        var link = Link(connectionID: nextConnectionID, interface: interface, configured: configured, lastSeen: now)
        if !configured { _ = link.output.recordFailure() }
        links[interface.id] = link
        if configured { startAttributes(interface.id) }
    }

    /// Once per connection, after the first successful settings write: Steam's own queries,
    /// each a feature-1 SET_REPORT then GET_REPORT. A failed query leaves its fields absent.
    private func startAttributes(_ key: UInt) {
        guard var link = links[key], link.attributes == nil, link.nextAttributeQuery == 0 else { return }
        link.attributes = SteamControllerAttributes(transport: link.interface.transport)
        links[key] = link
    }

    /// Runs the next query of this connection; publishes after the last one. Removing the link
    /// discards the queries that have not run.
    private func queryNextAttribute(_ key: UInt) {
        guard var link = links[key], var attributes = link.attributes else { return }
        let queries = SteamControllerAttributes.queries
        let index = link.nextAttributeQuery
        if index < queries.count {
            let query = queries[index]
            if link.interface.write(kIOHIDReportTypeFeature, query.frame) == kIOReturnSuccess, var reply = link.interface.readFeature() {
                if reply.first != SteamControllerSettings.featureReportID { reply.insert(SteamControllerSettings.featureReportID, at: 0) }
                if let payload = SteamControllerSettings.replyPayload(reply, command: query.command) {
                    switch index {
                    case 0: attributes.parseAttributeValues(payload)
                    case 1: attributes.parseDeviceInfo(payload)
                    default: attributes.parseStringAttribute(payload)
                    }
                }
            }
            link.nextAttributeQuery = index + 1
        }
        let finished = link.nextAttributeQuery >= queries.count
        link.attributes = finished ? nil : attributes
        links[key] = link
        guard finished, !attributes.isEmpty, !stopped else { return }
        publish(.attributes(link.connectionID, attributes))
    }

    public func maintain(now: TimeInterval) {
        guard !stopped else { return }
        if !denied.isEmpty, now >= nextAccessRetry, canMonitorInput() {
            // IOHIDManagerOpen marks the manager open even when individual devices were
            // denied. Retrying just the failed device keeps other player routes intact.
            nextAccessRetry = now + 5
            for id in Array(denied) {
                if let interface = interfaces[id] { matched(interface, status: interface.reopen(), now: now) }
            }
        }
        for (id, link) in links {
            if now - link.lastSeen >= 3 {
                removeLink(id, restore: true)
            } else if configure(link.interface, active: true) {
                links[id]?.configured = true
                links[id]?.output.recordSuccess()
                startAttributes(id)
                queryNextAttribute(id)
            } else if links[id]?.output.recordFailure() == true {
                retire(id, now: now)
            }
        }
        service(now: now)
    }

    private func removeLink(_ id: UInt, restore: Bool) {
        guard let link = links.removeValue(forKey: id) else { return }
        if restore {
            // Stop the motors and both pads' pulse and command engines, then lizard mode back on.
            for report in SteamHapticReport.stopAll { _ = link.interface.write(kIOHIDReportTypeOutput, report) }
            if link.configured { _ = configure(link.interface, active: false) }
        }
        if link.lastReport != nil { publish(.removed(link.connectionID)) }
    }

    private func configure(_ interface: Interface, active: Bool) -> Bool {
        // Feature 1 SET_SETTINGS_VALUES: lizard mode, raw IMU, Steam watchdog.
        interface.write(kIOHIDReportTypeFeature, SteamControllerSettings.link(active: active, motion: offersMotion)) == kIOReturnSuccess
    }
}
#endif
