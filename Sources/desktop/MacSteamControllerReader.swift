#if os(macOS)
import Foundation
import IOKit.hid
import OSLog
import SwiftlightCore

/// One serial queue owns the IOHID manager, its interfaces, and all input and output for this capture.
final class MacSteamControllerReader: @unchecked Sendable {
    enum Event: Sendable {
        case input(UInt64, SteamControllerReport)
        case removed(UInt64)
        case accessDenied(inputMonitoringGranted: Bool)
        case accessRestored
    }

    /// The manager's retained device object uniquely identifies a HID interface until removal.
    struct Interface {
        let id: UInt
        let product: Int
        let reopen: () -> IOReturn
        let write: (IOHIDReportType, [UInt8]) -> IOReturn

        init(id: UInt, product: Int, reopen: @escaping () -> IOReturn,
             write: @escaping (IOHIDReportType, [UInt8]) -> IOReturn) {
            self.id = id
            self.product = product
            self.reopen = reopen
            self.write = write
        }

        init(device: IOHIDDevice) {
            id = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
            product = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
            reopen = { IOHIDDeviceOpen(device, 0) }
            write = { type, report in
                IOHIDDeviceSetReport(device, type, CFIndex(report[0]), report, report.count)
            }
        }
    }

    private struct Link {
        let connectionID: UInt64
        let interface: Interface
        let rumble: SteamControllerRumble
        var configured: Bool
        var lastReport: SteamControllerReport?
        var lastSeen: TimeInterval
    }
    private static let log = Logger(subsystem: "net.edrisil.swiftlight", category: "SteamController")
    private static let queue = DispatchQueue(label: "net.edrisil.swiftlight.steam-hid")
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    private let publish: @Sendable (Event) -> Void
    private let canMonitorInput: () -> Bool
    private var interfaces: [UInt: Interface] = [:]
    private var denied: Set<UInt> = []
    private var warnedAccess: Bool?
    private var nextAccessRetry = -TimeInterval.infinity
    private var nextConnectionID: UInt64 = 0
    private var links: [UInt: Link] = [:]
    private var timer: DispatchSourceTimer?
    private var stopped = false

    init(canMonitorInput: @escaping () -> Bool = { MacSteamControllerAccess.authorized },
         publish: @escaping @Sendable (Event) -> Void) {
        self.canMonitorInput = canMonitorInput
        self.publish = publish
    }

    func start() { Self.queue.async { [self] in startOnQueue() } }

    private func startOnQueue() {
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
            let reader = owner.takeRetainedValue()
            _ = IOHIDManagerClose(reader.manager, 0)
        }
        let status = IOHIDManagerOpen(manager, 0)
        if status != kIOReturnSuccess {
            Self.log.error("Opening Steam Controller HID interfaces returned IOReturn \(status)")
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

    func stop() {
        Self.queue.async { [self] in
            stopped = true
            timer?.cancel()
            timer = nil
            for id in Array(links.keys) { removeLink(id, restore: true) }
            interfaces.removeAll()
            denied.removeAll()
            IOHIDManagerCancel(manager)
        }
    }

    func rumble(id: UInt64, low: UInt16, high: UInt16) {
        Self.queue.async { [self] in
            guard !stopped, let link = links.values.first(where: { $0.connectionID == id }) else { return }
            link.rumble.set(low: low, high: high)
        }
    }

    private static func isPermissionError(_ status: IOReturn) -> Bool {
        status == kIOReturnNotPermitted || status == kIOReturnNotPrivileged
    }

    private func reportDenied() {
        let granted = canMonitorInput()
        if warnedAccess != granted {
            warnedAccess = granted
            Self.log.error("macOS denied opening a Steam Controller HID interface (Input Monitoring granted: \(granted))")
            publish(.accessDenied(inputMonitoringGranted: granted))
        }
    }

    private func clearDenial(id: UInt) {
        if denied.remove(id) != nil, denied.isEmpty, warnedAccess != nil {
            warnedAccess = nil
            publish(.accessRestored)
        }
    }

    func matched(_ interface: Interface, status: IOReturn, now: TimeInterval) {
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

    func detached(id: UInt) {
        interfaces.removeValue(forKey: id)
        clearDenial(id: id)
        removeLink(id, restore: false)
    }

    func receive(id: UInt, reportID: UInt32, bytes: UnsafeBufferPointer<UInt8>, now: TimeInterval) {
        guard !stopped, bytes.first.map(UInt32.init) == reportID, let interface = interfaces[id] else { return }
        if reportID == 0x46 || reportID == 0x79 {
            guard bytes.count >= 2 else { return }
            if bytes[1] == 1 { removeLink(id, restore: false) }
            if bytes[1] == 2 { connect(interface, now: now) }
            return
        }
        guard let report = SteamControllerReport(bytes: bytes) else { return }
        clearDenial(id: id)
        connect(interface, now: now)
        guard var link = links[id] else { return }
        let changed = report != link.lastReport
        link.lastReport = report
        link.lastSeen = now
        links[id] = link
        if changed { publish(.input(link.connectionID, report)) }
    }

    private func connect(_ interface: Interface, now: TimeInterval) {
        guard links[interface.id] == nil else { return }
        // A valid input report identifies the controller even if its separate settings
        // write fails. Retry desktop-mode suppression at the maintenance interval.
        let configured = configure(interface, active: true)
        if !configured { Self.log.error("Could not configure Steam Controller desktop mapping. Retrying.") }
        nextConnectionID &+= 1
        let rumble = SteamControllerRumble(queue: Self.queue) {
            interface.write(kIOHIDReportTypeOutput, $0) == kIOReturnSuccess
        }
        links[interface.id] = Link(connectionID: nextConnectionID, interface: interface,
                                   rumble: rumble, configured: configured, lastSeen: now)
    }

    func maintain(now: TimeInterval) {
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
            }
        }
    }

    private func removeLink(_ id: UInt, restore: Bool) {
        guard let link = links.removeValue(forKey: id) else { return }
        link.rumble.stop()
        if restore, link.configured { _ = configure(link.interface, active: false) }
        if link.lastReport != nil { publish(.removed(link.connectionID)) }
    }

    private func configure(_ interface: Interface, active: Bool) -> Bool {
        var report = [UInt8](repeating: 0, count: 64)
        // Feature 1 SET_SETTINGS_VALUES: lizard mode, raw IMU, Steam watchdog.
        report.replaceSubrange(0..<12, with: [1, 0x87, 9, 9, active ? 0 : 1, 0, 48, 0, 0, 71, 0, 0])
        return interface.write(kIOHIDReportTypeFeature, report) == kIOReturnSuccess
    }
}
#endif
