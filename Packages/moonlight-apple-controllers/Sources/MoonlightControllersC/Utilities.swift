#if canImport(GameController)
import Foundation
import CMoonlightControllers
import MoonlightAppleControllers
import MoonlightControllerCore

// Core utility routes (Addendum A clause 4): fixed-width parse/value functions over the existing
// Swift parsers, and opaque Flow/BLELink owners over the existing Swift state machine and link.
// No engine is copied. Ordinary main-thread rule; owners follow the handle/context rules.

@c public func mcl_parse_steam_report(_ bytes: UnsafePointer<UInt8>?, _ count: UInt, _ out: UnsafeMutablePointer<mcl_steam_report>?) -> mcl_status {
    onMain((bytes, out)) { args in
        let (bytes, out) = args
        guard let bytes, let out else { return MCL_INVALID_ARGUMENT }
        guard let r = SteamControllerReport(bytes: UnsafeBufferPointer(start: bytes, count: Int(count))) else { return MCL_INVALID_ARGUMENT }
        out.pointee = mcl_steam_report(r)
        return MCL_OK
    }
}

@c public func mcl_parse_steam_battery(_ bytes: UnsafePointer<UInt8>?, _ count: UInt, _ state: UnsafeMutablePointer<UInt8>?,
                                       _ percent: UnsafeMutablePointer<UInt8>?) -> mcl_status {
    onMain((bytes, state, percent)) { args in
        let (bytes, state, percent) = args
        guard let bytes, let state, let percent else { return MCL_INVALID_ARGUMENT }
        guard let b = SteamControllerBattery(bytes: UnsafeBufferPointer(start: bytes, count: Int(count))) else { return MCL_INVALID_ARGUMENT }
        state.pointee = b.state.rawValue; percent.pointee = b.percent ?? 0xFF
        return MCL_OK
    }
}

@c public func mcl_parse_steam_imu(_ bytes: UnsafePointer<UInt8>?, _ count: UInt, _ accelerometer: UnsafeMutablePointer<mcl_motion_sample>?,
                                   _ gyroscope: UnsafeMutablePointer<mcl_motion_sample>?) -> mcl_status {
    onMain((bytes, accelerometer, gyroscope)) { args in
        let (bytes, accelerometer, gyroscope) = args
        guard let bytes, let accelerometer, let gyroscope else { return MCL_INVALID_ARGUMENT }
        guard let s = SteamControllerIMU.samples(UnsafeBufferPointer(start: bytes, count: Int(count))) else { return MCL_INVALID_ARGUMENT }
        accelerometer.pointee = mcl_motion_sample(s.accelerometer); gyroscope.pointee = mcl_motion_sample(s.gyroscope)
        return MCL_OK
    }
}

@c public func mcl_steam_haptic_report_size(_ id: UInt8, _ out: UnsafeMutablePointer<UInt>?) -> mcl_status {
    onMain(out) { out in
        guard let out else { return MCL_INVALID_ARGUMENT }
        guard let size = SteamHapticReport.size(id) else { return MCL_INVALID_ARGUMENT }
        out.pointee = UInt(size)
        return MCL_OK
    }
}

@c public func mcl_steam_haptic_report_is_valid(_ report: UnsafePointer<UInt8>?, _ count: UInt, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain((report, out)) { args in
        let (report, out) = args
        guard let out, let bytes = bytesArray(report, Int(count)) else { return MCL_INVALID_ARGUMENT }
        out.pointee = SteamHapticReport.isValid(bytes) ? 1 : 0
        return MCL_OK
    }
}

// MARK: Bluetooth LE flow owner

@c public func mcl_ble_flow_create(_ authorization: UInt32, _ remembered: UnsafePointer<mcl_uuid>?, _ userDisconnected: Int32,
                                   _ out: UnsafeMutablePointer<mcl_ble_flow_ref>?) -> mcl_status {
    onMain((remembered, out)) { args in
        let (remembered, out) = args
        guard let out, let auth = flowAuthorization(authorization) else { return MCL_INVALID_ARGUMENT }
        let registry = Registry.shared
        let id = registry.makeID()
        registry.flows[id] = FlowRecord(flow: SteamControllerBluetoothFlow(authorization: auth, remembered: remembered?.pointee.value,
                                                                           userDisconnected: userDisconnected != 0))
        out.pointee = mcl_ble_flow_ref(id: id)
        return MCL_OK
    }
}

@c public func mcl_ble_flow_handle(_ ref: mcl_ble_flow_ref, _ event: UnsafePointer<mcl_ble_flow_event>?,
                                   _ commands: UnsafeMutablePointer<mcl_ble_flow_command>?, _ capacity: UInt,
                                   _ count: UnsafeMutablePointer<UInt>?) -> mcl_status {
    onMain((event, commands, count)) { args in
        let (event, commands, count) = args
        guard let record = Registry.shared.flows[ref.id] else { return MCL_INVALID_HANDLE }
        guard let event, let count else { return MCL_INVALID_ARGUMENT }
        guard versionOK(event.pointee.struct_size, event.pointee.version, MemoryLayout<mcl_ble_flow_event>.size) else { return MCL_VERSION_MISMATCH }
        guard let value = event.pointee.value else { return MCL_INVALID_ARGUMENT }
        var next = record.flow
        let result = next.handle(value)
        // A buffer too small leaves the flow unchanged.
        guard result.count <= Int(capacity), result.isEmpty || commands != nil else { return MCL_INVALID_ARGUMENT }
        record.flow = next
        for (i, c) in result.enumerated() { commands![i] = mcl_ble_flow_command(c) }
        count.pointee = UInt(result.count)
        return MCL_OK
    }
}

@c public func mcl_ble_flow_display(_ ref: mcl_ble_flow_ref, _ out: UnsafeMutablePointer<mcl_ble_display>?) -> mcl_status {
    onMain(out) { out in
        guard let record = Registry.shared.flows[ref.id] else { return MCL_INVALID_HANDLE }
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = mcl_ble_display(record.flow.display)
        return MCL_OK
    }
}

@c public func mcl_ble_flow_destroy(_ ref: mcl_ble_flow_ref) -> mcl_status {
    onMain {
        guard Registry.shared.flows.removeValue(forKey: ref.id) != nil else { return MCL_INVALID_HANDLE }
        return MCL_OK
    }
}

// MARK: Bluetooth LE link owner

/// The GATT side of one Core link, over the client's vtable. The link holds it weakly; the
/// record holds it strongly until destroy.
@MainActor final class LinkRecord: SteamControllerGATT {
    let vtable: mcl_ble_gatt
    var link: SteamControllerBLELink?
    var frames = 0
    init(vtable: mcl_ble_gatt) { self.vtable = vtable }

    func frame<T>(_ body: () -> T) -> T { frames += 1; defer { frames -= 1 }; return body() }

    nonisolated func writeFeature(_ bytes: [UInt8]) {
        MainActor.assumeIsolated { frame { bytes.withUnsafeBufferPointer { vtable.write_feature?(vtable.context, $0.baseAddress, $0.count) } } }
    }
    nonisolated func readFeature() { MainActor.assumeIsolated { frame { vtable.read_feature?(vtable.context) } } }
    nonisolated func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool {
        MainActor.assumeIsolated {
            frame { bytes.withUnsafeBufferPointer { (vtable.write_output?(vtable.context, reportID, $0.baseAddress, $0.count) ?? 0) != 0 } }
        }
    }

    func publish(_ event: SteamControllerLinkEvent) {
        var e = mcl_link_event()
        var samples: [mcl_motion_sample] = []
        switch event {
        case .connected(let id, let transport, let battery):
            e.kind = UInt32(MCL_NATIVE_CONNECTED); e.connection = id; e.transport = transport.rawValue; e.reports_battery = battery ? 1 : 0
        case .input(let id, let r): e.kind = UInt32(MCL_NATIVE_INPUT); e.connection = id; e.report = mcl_steam_report(r)
        case .baseline(let id, let r, let epoch):
            e.kind = UInt32(MCL_NATIVE_BASELINE); e.connection = id; e.report = mcl_steam_report(r); e.epoch = epoch
        case .motion(let id, let s): e.kind = UInt32(MCL_NATIVE_MOTION); e.connection = id; samples = s.map(mcl_motion_sample.init)
        case .battery(let id, let b): e.kind = UInt32(MCL_NATIVE_BATTERY); e.connection = id; e.battery_state = b.state.rawValue; e.battery_percent = b.percent ?? 0xFF
        case .attributes(let id, let a): e.kind = UInt32(MCL_NATIVE_ATTRIBUTES); e.connection = id; e.attributes = mcl_steam_attributes(a)
        }
        frame {
            samples.withUnsafeBufferPointer { buffer in
                e.samples = buffer.baseAddress; e.sample_count = buffer.count
                vtable.on_event?(vtable.context, &e)
            }
        }
    }
}

@c public func mcl_ble_link_create(_ connection: UInt64, _ gatt: UnsafePointer<mcl_ble_gatt>?, _ offersMotion: Int32, _ reportsBattery: Int32,
                                   _ now: Double, _ out: UnsafeMutablePointer<mcl_ble_link_ref>?) -> mcl_status {
    onMain((gatt, out)) { args in
        let (gatt, out) = args
        guard let gatt, let out else { return MCL_INVALID_ARGUMENT }
        guard versionOK(gatt.pointee.struct_size, gatt.pointee.version, MemoryLayout<mcl_ble_gatt>.size) else { return MCL_VERSION_MISMATCH }
        let record = LinkRecord(vtable: gatt.pointee)
        record.link = SteamControllerBLELink(connectionID: connection, gatt: record, offersMotion: offersMotion != 0,
                                             reportsBattery: reportsBattery != 0, now: now) { [weak record] event in
            MainActor.assumeIsolated { record?.publish(event) }
        }
        let id = Registry.shared.makeID()
        Registry.shared.links[id] = record
        out.pointee = mcl_ble_link_ref(id: id)
        return MCL_OK
    }
}

private func status(_ s: SteamControllerBLELink.Status) -> Int32 {
    switch s {
    case .active: MCL_LINK_ACTIVE
    case .retire: MCL_LINK_RETIRE
    case .stale: MCL_LINK_STALE
    }
}

@MainActor private func withLink(_ ref: mcl_ble_link_ref, _ body: (SteamControllerBLELink) -> mcl_status) -> mcl_status {
    guard let record = Registry.shared.links[ref.id], let link = record.link else { return MCL_INVALID_HANDLE }
    return body(link)
}

@MainActor private func withLinkStatus(_ ref: mcl_ble_link_ref, _ out: UnsafeMutablePointer<Int32>?,
                                       _ body: (SteamControllerBLELink) -> SteamControllerBLELink.Status?) -> mcl_status {
    guard let out else { return MCL_INVALID_ARGUMENT }
    return withLink(ref) { link in
        guard let s = body(link) else { return MCL_INVALID_ARGUMENT }
        out.pointee = status(s)
        return MCL_OK
    }
}

@c public func mcl_ble_link_notified(_ ref: mcl_ble_link_ref, _ reportID: UInt8, _ payload: UnsafePointer<UInt8>?, _ count: UInt, _ now: Double) -> mcl_status {
    onMain(payload) { payload in
        guard let bytes = bytesArray(payload, Int(count)) else { return MCL_INVALID_ARGUMENT }
        return withLink(ref) { $0.notified(reportID: reportID, payload: bytes, now: now); return MCL_OK }
    }
}
@c public func mcl_ble_link_feature_written(_ ref: mcl_ble_link_ref, _ success: Int32, _ now: Double, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in withLinkStatus(ref, out) { $0.featureWritten(success: success != 0, now: now) } }
}
@c public func mcl_ble_link_feature_read(_ ref: mcl_ble_link_ref, _ bytes: UnsafePointer<UInt8>?, _ count: UInt, _ hasBytes: Int32,
                                         _ now: Double, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain((bytes, out)) { args in
        let (bytes, out) = args
        let value: [UInt8]?
        if hasBytes != 0 { guard let b = bytesArray(bytes, Int(count)) else { return MCL_INVALID_ARGUMENT }; value = b } else { value = nil }
        return withLinkStatus(ref, out) { $0.featureRead(value, now: now) }
    }
}
@c public func mcl_ble_link_output_written(_ ref: mcl_ble_link_ref, _ success: Int32, _ now: Double, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in withLinkStatus(ref, out) { $0.outputWritten(success: success != 0, now: now) } }
}
@c public func mcl_ble_link_tick(_ ref: mcl_ble_link_ref, _ now: Double, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in withLinkStatus(ref, out) { $0.tick(now: now) } }
}
@c public func mcl_ble_link_rumble(_ ref: mcl_ble_link_ref, _ low: UInt16, _ high: UInt16, _ now: Double, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in withLinkStatus(ref, out) { $0.rumble(low: low, high: high, now: now) } }
}
@c public func mcl_ble_link_haptic(_ ref: mcl_ble_link_ref, _ report: UnsafePointer<UInt8>?, _ count: UInt, _ now: Double,
                                   _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain((report, out)) { args in
        let (report, out) = args
        guard let bytes = bytesArray(report, Int(count)) else { return MCL_INVALID_ARGUMENT }
        return withLinkStatus(ref, out) { $0.haptic(bytes, now: now) }
    }
}
@c public func mcl_ble_link_host_settings(_ ref: mcl_ble_link_ref, _ command: UInt8, _ triples: UnsafePointer<UInt8>?, _ count: UInt,
                                          _ now: Double, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain((triples, out)) { args in
        let (triples, out) = args
        guard let bytes = bytesArray(triples, Int(count)) else { return MCL_INVALID_ARGUMENT }
        return withLinkStatus(ref, out) { $0.hostSettings(command: command, triples: bytes, now: now) }
    }
}
@c public func mcl_ble_link_set_motion_rate(_ ref: mcl_ble_link_ref, _ sensor: UInt8, _ hz: UInt16) -> mcl_status {
    onMain {
        guard let s = MotionSensor(rawValue: sensor) else { return MCL_INVALID_ARGUMENT }
        return withLink(ref) { $0.setMotionRate(s, hz: hz); return MCL_OK }
    }
}
@c public func mcl_ble_link_resume_input(_ ref: mcl_ble_link_ref, _ epoch: UInt64) -> mcl_status {
    onMain { withLink(ref) { $0.resumeInput(epoch: epoch); return MCL_OK } }
}
@c public func mcl_ble_link_restore(_ ref: mcl_ble_link_ref, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        guard let out else { return MCL_INVALID_ARGUMENT }
        return withLink(ref) { out.pointee = Int32($0.restore()); return MCL_OK }
    }
}
@c public func mcl_ble_link_destroy(_ ref: mcl_ble_link_ref) -> mcl_status {
    onMain {
        let registry = Registry.shared
        guard let record = registry.links.removeValue(forKey: ref.id) else { return MCL_INVALID_HANDLE }
        // Dispose on a fresh turn once no GATT or event frame of this link remains.
        registry.dispose(when: { record.frames == 0 }) {
            record.link = nil
            record.vtable.dispose?(record.vtable.context)
        }
        return MCL_OK
    }
}

// MARK: Stage C3: iOS Bluetooth LE central

#if os(iOS)
/// The client's store and change callbacks. Saves and changes arrive on the central's private
/// queue; the frame counter is lock-guarded. Its deinit (after the central releases it) is the
/// barrier for disposal: no store or change call can follow.
final class BLEClientAdapter: SteamControllerBluetoothStore, @unchecked Sendable {
    let vtable: mcl_ble_client
    private let lock = NSLock()
    private var frames = 0
    init(vtable: mcl_ble_client) { self.vtable = vtable }
    private func frame<T>(_ body: () -> T) -> T {
        lock.lock(); frames += 1; lock.unlock()
        defer { lock.lock(); frames -= 1; lock.unlock() }
        return body()
    }
    func loadRemembered() -> UUID? {
        frame {
            var id = mcl_uuid()
            return (vtable.load_remembered?(vtable.context, &id) ?? 0) != 0 ? id.value : nil
        }
    }
    func saveRemembered(_ id: UUID) { frame { var u = mcl_uuid(id); vtable.save_remembered?(vtable.context, &u) } }
    func loadUserDisconnected() -> Bool { frame { (vtable.load_user_disconnected?(vtable.context) ?? 0) != 0 } }
    func saveUserDisconnected(_ value: Bool) { frame { vtable.save_user_disconnected?(vtable.context, value ? 1 : 0) } }
    func change(_ display: SteamControllerBluetoothDisplay, _ ids: [UUID]) {
        frame {
            var d = mcl_ble_display(display)
            let uuids = ids.map(mcl_uuid.init)
            uuids.withUnsafeBufferPointer { vtable.on_change?(vtable.context, &d, $0.baseAddress, $0.count) }
        }
    }
    deinit {
        let vtable = Unchecked(value: vtable)
        DispatchQueue.main.async { vtable.value.dispose?(vtable.value.context) }
    }
}

/// One central and the BLE sources made from it, so destroy can refuse while one is unstopped.
@MainActor final class CentralRecord {
    var central: SteamControllerBluetoothCentral?
    private let unstopped = UncheckedCounter()
    init(central: SteamControllerBluetoothCentral) { self.central = central }
    var hasUnstoppedSource: Bool { unstopped.value > 0 }
    func makeSource(publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) -> (any NativeSteamControllerSource)? {
        guard let central else { return nil }
        return TrackedSource(central.makeSource(publish: publish), counter: unstopped)
    }
}

final class UncheckedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func add(_ delta: Int) { lock.lock(); count += delta; lock.unlock() }
}

final class TrackedSource: NativeSteamControllerSource, @unchecked Sendable {
    let inner: any NativeSteamControllerSource
    let counter: UncheckedCounter
    private let lock = NSLock()
    private var completed = false
    init(_ inner: any NativeSteamControllerSource, counter: UncheckedCounter) { self.inner = inner; self.counter = counter; counter.add(1) }
    func start() { inner.start() }
    func stop(completion: @escaping @Sendable () -> Void) {
        inner.stop { [self] in
            lock.lock(); let first = !completed; completed = true; lock.unlock()
            if first { counter.add(-1) }
            completion()
        }
    }
    func rumble(id: UInt64, low: UInt16, high: UInt16) { inner.rumble(id: id, low: low, high: high) }
    func haptic(id: UInt64, report: [UInt8]) { inner.haptic(id: id, report: report) }
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) { inner.hostSettings(id: id, command: command, triples: triples) }
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) { inner.setMotionRate(id: id, sensor: sensor, hz: hz) }
    func resumeInput(epoch: UInt64) { inner.resumeInput(epoch: epoch) }
}
#endif

@c public func mcl_ble_central_create(_ client: UnsafePointer<mcl_ble_client>?, _ out: UnsafeMutablePointer<mcl_ble_central_ref>?) -> mcl_status {
    onMain((client, out)) { args in
        let (client, out) = args
        #if os(iOS)
        guard let client, let out else { return MCL_INVALID_ARGUMENT }
        guard versionOK(client.pointee.struct_size, client.pointee.version, MemoryLayout<mcl_ble_client>.size) else { return MCL_VERSION_MISMATCH }
        let adapter = BLEClientAdapter(vtable: client.pointee)
        // Never prompts: the engine creates its CoreBluetooth manager only when the flow says so.
        let central = SteamControllerBluetoothCentral(store: adapter) { [adapter] display, ids in adapter.change(display, ids) }
        let id = Registry.shared.makeID()
        Registry.shared.centrals[id] = CentralRecord(central: central)
        out.pointee = mcl_ble_central_ref(id: id)
        return MCL_OK
        #else
        return MCL_UNSUPPORTED_PLATFORM
        #endif
    }
}

@c public func mcl_ble_central_handle(_ ref: mcl_ble_central_ref, _ event: UnsafePointer<mcl_ble_flow_event>?) -> mcl_status {
    onMain(event) { event in
        #if os(iOS)
        guard let record = Registry.shared.centrals[ref.id] as? CentralRecord, let central = record.central else { return MCL_INVALID_HANDLE }
        guard let event else { return MCL_INVALID_ARGUMENT }
        guard versionOK(event.pointee.struct_size, event.pointee.version, MemoryLayout<mcl_ble_flow_event>.size) else { return MCL_VERSION_MISMATCH }
        guard let value = event.pointee.value else { return MCL_INVALID_ARGUMENT }
        central.handle(value)
        return MCL_OK
        #else
        return MCL_UNSUPPORTED_PLATFORM
        #endif
    }
}

@c public func mcl_ble_authorization(_ out: UnsafeMutablePointer<UInt32>?) -> mcl_status {
    onMain(out) { out in
        #if os(iOS)
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = rawAuthorization(SteamControllerBluetoothCentral.currentAuthorization)
        return MCL_OK
        #else
        return MCL_UNSUPPORTED_PLATFORM
        #endif
    }
}

@c public func mcl_ble_central_destroy(_ ref: mcl_ble_central_ref) -> mcl_status {
    onMain {
        #if os(iOS)
        guard let record = Registry.shared.centrals[ref.id] as? CentralRecord else { return MCL_INVALID_HANDLE }
        guard !record.hasUnstoppedSource else { return MCL_BUSY }
        Registry.shared.centrals[ref.id] = nil
        // Releasing the central releases the client adapter once its queued work is done; the
        // adapter's deinit disposes the client context on a fresh main turn.
        record.central = nil
        return MCL_OK
        #else
        return MCL_UNSUPPORTED_PLATFORM
        #endif
    }
}
#endif
