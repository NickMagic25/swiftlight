#if os(macOS)
import Foundation
import GameController
import IOKit.hid
import MoonlightControllerCore

/// Ties a GameController DualSense to its own HID interface on macOS, only when that can be
/// done with certainty, and opens it without seizing it: GameController and every other client
/// keep receiving the device's input.
///
/// GameController exposes no identity that names a HID interface. A view is tied only when it
/// is the one DualSense view not already tied and exactly one interface is not already tied;
/// any other count leaves the view on the GameController route. Synthetic interfaces the system
/// creates for compatibility (`GCSyntheticDevice`) are never candidates.
@MainActor enum MacDualSenseHID {
    /// Interfaces held by open links, by registry entry ID.
    private static var held: Set<UInt64> = []
    /// Views with a link.
    private static var tied: Set<ObjectIdentifier> = []

    enum Outcome {
        case linked(MacDualSenseLink)
        case unmatched(candidates: Int)
        case openFailed(code: Int32)
    }

    static func isDualSense(_ controller: GCController) -> Bool { controller.extendedGamepad is GCDualSenseGamepad }

    /// Opens the interface of `controller`, one of the `connected` views, if it can be named.
    static func link(for controller: GCController, connected: [GCController]) -> Outcome {
        let views = connected.filter { isDualSense($0) && !tied.contains(ObjectIdentifier($0)) }
        let found = interfaces()
        let candidates = found.filter { !held.contains($0.entry) }
        // Each found service was retained for this call: those already held are released here.
        for interface in found where held.contains(interface.entry) { IOObjectRelease(interface.service) }
        guard views.count == 1, views[0] === controller, candidates.count == 1 else {
            for candidate in candidates { IOObjectRelease(candidate.service) }
            return .unmatched(candidates: candidates.count)
        }
        let candidate = candidates[0]
        defer { IOObjectRelease(candidate.service) }
        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, candidate.service) else {
            return .openFailed(code: kIOReturnNoDevice)
        }
        let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard status == kIOReturnSuccess else { return .openFailed(code: status) }
        let view = ObjectIdentifier(controller)
        held.insert(candidate.entry); tied.insert(view)
        let link = MacDualSenseLink(device: device, transport: candidate.transport) {
            held.remove(candidate.entry); tied.remove(view)
        }
        return .linked(link)
    }

    private struct Interface { let service: io_service_t; let entry: UInt64; let transport: DualSenseHID.Transport }

    /// The physical DualSense HID interfaces present now. Each service is retained for the caller.
    private static func interfaces() -> [Interface] {
        var found: [Interface] = []
        for product in DualSenseHID.productIDs {
            guard let matching = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary? else { continue }
            matching[kIOHIDVendorIDKey] = DualSenseHID.vendorID
            matching[kIOHIDProductIDKey] = product
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == kIOReturnSuccess else { continue }
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
                let synthetic = IORegistryEntryCreateCFProperty(service, "GCSyntheticDevice" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Bool ?? false
                let transport = IORegistryEntryCreateCFProperty(service, kIOHIDTransportKey as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
                var entry: UInt64 = 0
                guard !synthetic, IORegistryEntryGetRegistryEntryID(service, &entry) == kIOReturnSuccess,
                      let transport = transport.flatMap(Self.transport) else { IOObjectRelease(service); continue }
                found.append(Interface(service: service, entry: entry, transport: transport))
            }
        }
        return found
    }

    /// Only the transports whose framing is known; any other is not a candidate.
    private static func transport(_ name: String) -> DualSenseHID.Transport? {
        switch name {
        case kIOHIDTransportUSBValue: .usb
        case kIOHIDTransportBluetoothValue: .bluetooth
        default: nil
        }
    }
}

/// One open, non-seized DualSense HID interface. Input reports, writes and closing all run on
/// one serial queue, so a write requested before `close` reaches the device before it closes.
@MainActor final class MacDualSenseLink: DualSenseNativeLink {
    nonisolated static let queue = DispatchQueue(label: "moonlight-apple-controllers.dualsense-hid")

    let transport: DualSenseHID.Transport
    let readsTouch = true
    var onTouch: (@MainActor (TouchContacts) -> Void)?
    var onOutputFailure: (@MainActor (Int32) -> Void)?
    var onRemoved: (@MainActor () -> Void)?
    private let core: Core
    private var closed = false
    private let released: @MainActor () -> Void

    init(device: IOHIDDevice, transport: DualSenseHID.Transport, released: @escaping @MainActor () -> Void) {
        self.transport = transport
        self.released = released
        core = Core(device: device, transport: transport)
        core.start(link: self)
    }

    func writeTriggers(left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram?) {
        guard !closed else { return }
        let core = core
        Self.queue.async { core.write(left: left, right: right) }
    }

    func close(completion: @escaping @Sendable () -> Void) {
        guard !closed else { return core.whenClosed(completion) }
        closed = true
        onTouch = nil; onOutputFailure = nil; onRemoved = nil
        released()
        core.close(completion)
    }

    private(set) var deliveringPublication: UInt64?

    func touchSnapshot() -> DualSenseTouchSnapshot? { core.publisher.snapshot() }

    fileprivate func deliverTouch(_ contacts: TouchContacts, publication: UInt64) {
        guard !closed, let onTouch else { return }
        let outer = deliveringPublication
        deliveringPublication = publication
        onTouch(contacts)
        deliveringPublication = outer
    }
    fileprivate func deliverFailure(_ code: Int32) { if !closed { onOutputFailure?(code) } }
    fileprivate func deliverRemoval() { if !closed { onRemoved?() } }

    /// The queue's side. Every member is used on `queue` only, apart from `start`, which runs
    /// before activation, and the publisher's snapshot, which is locked.
    private final class Core: @unchecked Sendable {
        let device: IOHIDDevice
        let transport: DualSenseHID.Transport
        private var buffer: UnsafeMutablePointer<UInt8>
        private static let bufferSize = 128
        private var sequence: UInt8 = 0
        let publisher = DualSenseTouchPublisher()
        private var closing = false
        private var cancelled = false
        private var completions: [@Sendable () -> Void] = []
        private weak var link: MacDualSenseLink?

        init(device: IOHIDDevice, transport: DualSenseHID.Transport) {
            self.device = device
            self.transport = transport
            buffer = .allocate(capacity: Self.bufferSize)
            buffer.initialize(repeating: 0, count: Self.bufferSize)
        }

        func start(link: MacDualSenseLink) {
            self.link = link
            let owner = Unmanaged.passRetained(self)
            let context = owner.toOpaque()
            IOHIDDeviceRegisterInputReportCallback(device, buffer, Self.bufferSize, { context, result, _, _, reportID, bytes, length in
                guard result == kIOReturnSuccess, let context, length > 0 else { return }
                let core = Unmanaged<Core>.fromOpaque(context).takeUnretainedValue()
                core.receive(reportID: reportID, Array(UnsafeBufferPointer(start: bytes, count: length)))
            }, context)
            IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
                guard let context else { return }
                Unmanaged<Core>.fromOpaque(context).takeUnretainedValue().removed()
            }, context)
            IOHIDDeviceSetDispatchQueue(device, MacDualSenseLink.queue)
            IOHIDDeviceSetCancelHandler(device) {
                // No callback runs after this one; the core is released here.
                let core = owner.takeRetainedValue()
                IOHIDDeviceClose(core.device, IOOptionBits(kIOHIDOptionsTypeNone))
                core.finish()
            }
            IOHIDDeviceActivate(device)
        }

        private func receive(reportID: UInt32, _ bytes: [UInt8]) {
            guard !closing, let records = DualSenseHID.touchRecords(DualSenseHID.frame(reportID: reportID, bytes)) else { return }
            // Numbered as published, so the manager can tell these from a later epoch's.
            for (publication, contacts) in publisher.publish(records) {
                DispatchQueue.main.async { [weak link] in
                    MainActor.assumeIsolated { link?.deliverTouch(contacts, publication: publication) }
                }
            }
        }

        func write(left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram?) {
            guard !closing, let report = DualSenseHID.triggerOutputReport(transport, sequence: sequence, left: left, right: right) else { return }
            sequence = (sequence + 1) & 0x0f
            let status = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(report[0]), report, report.count)
            guard status != kIOReturnSuccess else { return }
            DispatchQueue.main.async { [weak link] in MainActor.assumeIsolated { link?.deliverFailure(status) } }
        }

        private func removed() {
            DispatchQueue.main.async { [weak link] in MainActor.assumeIsolated { link?.deliverRemoval() } }
        }

        /// Called on the main actor: earlier writes still run first.
        func close(_ completion: @escaping @Sendable () -> Void) {
            MacDualSenseLink.queue.async { [self] in
                completions.append(completion)
                guard !closing else { return }
                closing = true
                IOHIDDeviceCancel(device)
            }
        }

        func whenClosed(_ completion: @escaping @Sendable () -> Void) {
            MacDualSenseLink.queue.async { [self] in
                if cancelled { completion() } else { completions.append(completion) }
            }
        }

        private func finish() {
            cancelled = true
            buffer.deallocate()
            let done = completions; completions = []
            for completion in done { completion() }
        }
    }
}
#endif
