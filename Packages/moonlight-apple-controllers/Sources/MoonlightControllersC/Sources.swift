#if canImport(GameController)
import Foundation
import os
import CMoonlightControllers
import MoonlightAppleControllers
import MoonlightControllerCore

/// One custom source's endpoint. It is the only state the any-thread ingress functions touch:
/// they never read the main-actor registry or wait for main. Every field is guarded by `lock`.
final class SourceEndpoint: @unchecked Sendable {
    enum Binding { case unbound, bound, released }
    let id: UInt64
    let vtable: mcl_source_vtable
    private let lock = NSLock()
    private var binding = Binding.unbound
    private var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
    private var started = false
    private var stopRequested = false
    private var stopCompleted = false
    private var completions: [@Sendable () -> Void] = []
    private var adapterReleased = false
    /// vtable calls (main) and ingress calls (any thread) still on the stack.
    private var frames = 0
    private var disposeQueued = false

    init(id: UInt64, vtable: mcl_source_vtable) { self.id = id; self.vtable = vtable }

    // Table of live endpoints, for the any-thread ingress functions.
    private static let tableLock = NSLock()
    nonisolated(unsafe) private static var table: [UInt64: SourceEndpoint] = [:]
    static func register(_ e: SourceEndpoint) { tableLock.lock(); table[e.id] = e; tableLock.unlock() }
    static func lookup(_ id: UInt64) -> SourceEndpoint? { tableLock.lock(); defer { tableLock.unlock() }; return table[id] }
    /// Ids of disposed endpoints, so a late publish or stop completion from a source worker gets
    /// the same status whether or not disposal has happened yet (ENDED / ALREADY_FIRED), and only
    /// an id never issued gets INVALID_HANDLE. One entry per source ever created; the value says
    /// whether the engine had asked it to stop.
    nonisolated(unsafe) private static var retired: [UInt64: Bool] = [:]
    static func retiredStopRequested(_ id: UInt64) -> Bool? { tableLock.lock(); defer { tableLock.unlock() }; return retired[id] }
    private static func unregister(_ id: UInt64, stopRequested: Bool) {
        tableLock.lock(); table[id] = nil; retired[id] = stopRequested; tableLock.unlock()
    }

    /// Hands an unbound source to the engine's capture. False if it was bound or released.
    func bind(_ publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard binding == .unbound else { return false }
        binding = .bound; self.publish = publish
        return true
    }

    /// The client releases a source it never handed to a session.
    func releaseUnbound() -> Bool {
        lock.lock()
        guard binding == .unbound else { lock.unlock(); return false }
        binding = .released; stopCompleted = true; adapterReleased = true
        lock.unlock()
        disposeIfDone()
        return true
    }

    // MARK: Engine → client (main thread, as the engine calls its source)

    func call(_ body: (mcl_source_vtable) -> Void) {
        lock.lock(); frames += 1; lock.unlock()
        body(vtable)
        lock.lock(); frames -= 1; lock.unlock()
        disposeIfDone()
    }

    func start() {
        lock.lock()
        guard !started, !stopRequested else { lock.unlock(); return } // one-shot
        started = true
        lock.unlock()
        call { $0.start?($0.context, mcl_source_publisher(id: id)) }
    }

    func stop(_ completion: @escaping @Sendable () -> Void) {
        lock.lock()
        if stopCompleted { lock.unlock(); completion(); return }
        completions.append(completion)
        let first = !stopRequested
        stopRequested = true
        lock.unlock()
        if first { call { $0.stop?($0.context, mcl_stop_token(id: id)) } }
    }

    func adapterDeinit() {
        lock.lock(); adapterReleased = true; lock.unlock()
        disposeIfDone()
    }

    // MARK: Client → engine (any thread)

    func publish(_ event: NativeSteamControllerEvent) -> mcl_status {
        lock.lock()
        defer { lock.unlock() }
        // Ingress closes at stop completion; before start there is nothing to publish to.
        guard binding == .bound, started, !stopCompleted, let publish else { return MCL_ENDED }
        // Calling under the lock keeps the source's serialized order across its threads. The
        // engine's publisher only enqueues main-queue work; it never waits for main.
        publish(event)
        return MCL_OK
    }

    func stopComplete() -> mcl_status {
        lock.lock()
        guard stopRequested else { lock.unlock(); return MCL_INVALID_ARGUMENT }
        guard !stopCompleted else { lock.unlock(); return MCL_ALREADY_FIRED }
        stopCompleted = true
        let pending = completions
        completions = []
        frames += 1
        lock.unlock()
        for completion in pending { completion() }
        lock.lock(); frames -= 1; lock.unlock()
        disposeIfDone()
        return MCL_OK
    }

    /// Dispose once: after stop completion (ingress closed), the engine's release of the source
    /// and every frame, on a fresh main turn.
    private func disposeIfDone() {
        lock.lock()
        guard stopCompleted, adapterReleased, frames == 0, !disposeQueued else { lock.unlock(); return }
        disposeQueued = true
        let stopRequested = stopRequested
        lock.unlock()
        Self.unregister(id, stopRequested: stopRequested)
        let vtable = Unchecked(value: vtable)
        DispatchQueue.main.async { vtable.value.dispose?(vtable.value.context) }
    }
}

/// The engine's view of one custom source. The engine calls it on the main actor.
final class CustomSourceAdapter: NativeSteamControllerSource, @unchecked Sendable {
    let endpoint: SourceEndpoint
    init(_ endpoint: SourceEndpoint) { self.endpoint = endpoint }
    deinit { endpoint.adapterDeinit() }
    func start() { endpoint.start() }
    func stop(completion: @escaping @Sendable () -> Void) { endpoint.stop(completion) }
    func rumble(id: UInt64, low: UInt16, high: UInt16) { endpoint.call { $0.rumble?($0.context, id, low, high) } }
    func haptic(id: UInt64, report: [UInt8]) {
        endpoint.call { vt in report.withUnsafeBufferPointer { vt.haptic?(vt.context, id, $0.baseAddress, $0.count) } }
    }
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) {
        endpoint.call { vt in triples.withUnsafeBufferPointer { vt.host_settings?(vt.context, id, command, $0.baseAddress, $0.count) } }
    }
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) {
        endpoint.call { $0.set_motion_rate?($0.context, id, sensor.rawValue, hz) }
    }
    func resumeInput(epoch: UInt64) { endpoint.call { $0.resume_input?($0.context, epoch) } }
}

extension mcl_native_event {
    /// Copies every borrowed payload into an owned engine value.
    var value: NativeSteamControllerEvent? {
        func report() -> SteamControllerReport? {
            guard let p = self.report, report_count > 0 else { return nil }
            return SteamControllerReport(bytes: UnsafeBufferPointer(start: p, count: report_count))
        }
        switch Int32(kind) {
        case MCL_NATIVE_CONNECTED:
            guard let t = SteamControllerAttributes.Transport(rawValue: transport) else { return nil }
            return .connected(connection, NativeSteamControllerLink(transport: t, reportsBattery: reports_battery != 0))
        case MCL_NATIVE_INPUT:
            guard let r = report() else { return nil }
            return .input(connection, r)
        case MCL_NATIVE_BASELINE:
            guard let r = report() else { return nil }
            return .baseline(connection, r, epoch: epoch)
        case MCL_NATIVE_MOTION:
            guard sample_count > 0, let samples else { return nil }
            var values: [MotionSample] = []
            for s in UnsafeBufferPointer(start: samples, count: sample_count) {
                guard let v = s.value else { return nil }
                values.append(v)
            }
            return .motion(connection, values)
        case MCL_NATIVE_BATTERY:
            guard let state = ControllerBatteryState(rawValue: battery_state) else { return nil }
            return .battery(connection, SteamControllerBattery(state: state, percent: battery_percent == 0xFF ? nil : battery_percent))
        case MCL_NATIVE_ATTRIBUTES:
            guard let a = attributes?.pointee.value else { return nil }
            return .attributes(connection, a)
        case MCL_NATIVE_REMOVED: return .removed(connection)
        case MCL_NATIVE_ACCESS_DENIED: return .accessDenied(inputMonitoringGranted: input_monitoring_granted != 0)
        case MCL_NATIVE_ACCESS_RESTORED: return .accessRestored
        default: return nil
        }
    }
}

// MARK: Ingress entry points (any thread)

@c public func mcl_source_publish(_ publisher: mcl_source_publisher, _ event: UnsafePointer<mcl_native_event>?) -> mcl_status {
    guard let event else { return MCL_INVALID_ARGUMENT }
    guard versionOK(event.pointee.struct_size, event.pointee.version, MemoryLayout<mcl_native_event>.size) else { return MCL_VERSION_MISMATCH }
    guard let endpoint = SourceEndpoint.lookup(publisher.id) else {
        return SourceEndpoint.retiredStopRequested(publisher.id) != nil ? MCL_ENDED : MCL_INVALID_HANDLE
    }
    guard let value = event.pointee.value else { return MCL_INVALID_ARGUMENT }
    return endpoint.publish(value)
}

@c public func mcl_source_stop_complete(_ token: mcl_stop_token) -> mcl_status {
    guard let endpoint = SourceEndpoint.lookup(token.id) else {
        switch SourceEndpoint.retiredStopRequested(token.id) {
        case true?: return MCL_ALREADY_FIRED
        case false?: return MCL_INVALID_ARGUMENT
        case nil: return MCL_INVALID_HANDLE
        }
    }
    return endpoint.stopComplete()
}

@c public func mcl_source_create(_ vtable: UnsafePointer<mcl_source_vtable>?, _ out: UnsafeMutablePointer<mcl_source_ref>?) -> mcl_status {
    onMain((vtable, out)) { args in
        let (vtable, out) = args
        guard let vtable, let out else { return MCL_INVALID_ARGUMENT }
        guard versionOK(vtable.pointee.struct_size, vtable.pointee.version, MemoryLayout<mcl_source_vtable>.size) else { return MCL_VERSION_MISMATCH }
        let endpoint = SourceEndpoint(id: Registry.shared.makeID(), vtable: vtable.pointee)
        SourceEndpoint.register(endpoint)
        out.pointee = mcl_source_ref(id: endpoint.id)
        return MCL_OK
    }
}

@c public func mcl_source_release(_ source: mcl_source_ref) -> mcl_status {
    onMain {
        guard let endpoint = SourceEndpoint.lookup(source.id) else { return MCL_INVALID_HANDLE }
        return endpoint.releaseUnbound() ? MCL_OK : MCL_BUSY
    }
}
#endif
