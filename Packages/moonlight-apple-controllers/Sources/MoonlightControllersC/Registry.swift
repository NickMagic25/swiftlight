#if canImport(GameController)
import Foundation
import CMoonlightControllers
import MoonlightAppleControllers
import MoonlightControllerCore

/// The C facade's main-actor registry. It maps generation tokens (never reused) to records and
/// holds the strong references. It adds no ordering of its own: sink, event, policy and source
/// behavior is the Swift engine's. Retirement and disposal callbacks run on fresh main-queue
/// turns from `sweep()`, only once their record conditions and every relevant frame allow.
@MainActor final class Registry {
    static let shared = Registry()

    private var nextID: UInt64 = 1
    func makeID() -> UInt64 { defer { nextID += 1 }; return nextID }

    /// Depth of presentation-policy calls: every ordinary mcl_* call inside one is rejected early.
    var presentationDepth = 0

    var managers: [UInt64: ManagerRecord] = [:]
    var sessions: [UInt64: SessionRecord] = [:]
    var notifications: [UInt64: NotificationRecord] = [:]
    var flows: [UInt64: FlowRecord] = [:]
    var links: [UInt64: LinkRecord] = [:]
    var centrals: [UInt64: AnyObject] = [:]
    /// Disposals waiting for their frames; run by `sweep()`.
    private var pendingDisposals: [() -> Bool] = []
    private var sweepScheduled = false

    // MARK: Lookup

    /// A session record whose handle is still valid (not released, not revoked).
    func session(_ ref: mcl_session_ref) -> SessionRecord? {
        guard let r = sessions[ref.id], !r.handleReleased else { return nil }
        return r
    }

    // MARK: Fresh-turn work

    func scheduleSweep() {
        guard !sweepScheduled else { return }
        sweepScheduled = true
        DispatchQueue.main.async { MainActor.assumeIsolated { Registry.shared.sweep() } }
    }

    /// Adds a disposal that runs on a later fresh turn once `ready` (checked there) holds.
    func dispose(when ready: @escaping @MainActor () -> Bool, _ action: @escaping @MainActor () -> Void) {
        pendingDisposals.append { guard ready() else { return false }; action(); return true }
        scheduleSweep()
    }

    private func sweep() {
        sweepScheduled = false
        // Only what was already terminal when this turn began is disposed in it. A notification
        // cancelled or fired during this sweep (by a fire, a retire or a disposal) is disposed on
        // the next turn, which that change scheduled; so is a disposal queued during this sweep.
        let terminalAtStart = Set(notifications.compactMap { $0.value.state == .fired || $0.value.state == .cancelled ? $0.key : nil })
        let work = pendingDisposals
        pendingDisposals = []
        // Sink retirement: ended, quiescent, no call or frame for it remains.
        for id in sessions.keys.sorted() {
            guard let r = sessions[id], !r.retired, r.observedQuiescent, !r.session.isActive, r.inFlight == 0,
                  (managers[r.managerID]?.frameDepth ?? 0) == 0 else { continue }
            r.retired = true
            r.sink.retire()
            // The engine dropped the presentation policy and source factory when the session
            // ended; the options context is released on a later turn than this retire.
            let options = r.options
            if options.dispose != nil { dispose(when: { true }) { options.dispose?(options.context) } }
            removeIfDone(r)
        }
        // Notifications: fire on a fresh turn; dispose on a later one.
        for id in notifications.keys.sorted() {
            guard let n = notifications[id] else { continue }
            switch n.state {
            case .due:
                n.state = .firing
                let manager = sessions[n.sessionID].flatMap { managers[$0.managerID] }
                manager?.frameDepth += 1
                n.vtable.fire?(n.vtable.context)
                manager?.frameDepth -= 1
                n.state = .fired
                scheduleSweep()
            case .fired, .cancelled:
                guard terminalAtStart.contains(id) else { break }
                n.state = .disposed
                notifications[id] = nil
                n.vtable.dispose?(n.vtable.context)
                if let s = sessions[n.sessionID] {
                    s.notifications.remove(id)
                    removeIfDone(s)
                }
            default: break
            }
        }
        let remaining = work.filter { !$0() }
        pendingDisposals = remaining + pendingDisposals
        // Something still waits on a frame or on its next fresh turn: look again then.
        let waitingRetire = sessions.values.contains { !$0.retired && $0.observedQuiescent && !$0.session.isActive }
        let waitingNotification = notifications.values.contains { [.due, .fired, .cancelled].contains($0.state) }
        if !pendingDisposals.isEmpty || waitingRetire || waitingNotification { scheduleSweep() }
    }

    /// Condition 1–6: removed once retired, every notification disposed and its handle released.
    func removeIfDone(_ r: SessionRecord) {
        guard r.retired, r.notifications.isEmpty, r.handleReleased, r.inFlight == 0 else { return }
        sessions[r.id] = nil
        managers[r.managerID]?.sessionIDs.remove(r.id)
    }

    /// Record conditions 1–5 (retired implies ended, quiescent and frame-free; notifications disposed).
    func eligibleForManagerDestroy(_ r: SessionRecord) -> Bool {
        r.retired && r.notifications.isEmpty && r.inFlight == 0
    }

    func observedQuiescent(_ id: UInt64) {
        guard let r = sessions[id] else { return }
        r.observedQuiescent = true
        for nid in r.notifications.sorted() where notifications[nid]?.state == .pending { notifications[nid]?.state = .due }
        scheduleSweep()
    }
}

@MainActor final class ManagerRecord {
    let id: UInt64
    let manager: ControllerManager
    let options: mcl_manager_options
    var frameDepth = 0
    var sessionIDs: Set<UInt64> = []
    /// Every attachment this manager reported, by its never-reused id.
    var attachmentIDs: [ControllerAttachment: UInt64] = [:]
    var attachments: [UInt64: ControllerAttachment] = [:]

    init(id: UInt64, manager: ControllerManager, options: mcl_manager_options) {
        self.id = id; self.manager = manager; self.options = options
    }

    @MainActor func attachmentID(_ a: ControllerAttachment) -> UInt64 {
        if let id = attachmentIDs[a] { return id }
        let id = Registry.shared.makeID()
        attachmentIDs[a] = id; attachments[id] = a
        return id
    }

    /// A client callback frame of this manager (sink, event, local input, factory, retire, fire).
    @MainActor func frame<T>(_ session: SessionRecord? = nil, _ body: () -> T) -> T {
        frameDepth += 1; session?.inFlight += 1
        defer {
            frameDepth -= 1; session?.inFlight -= 1
            if frameDepth == 0 { Registry.shared.scheduleSweep() }
        }
        return body()
    }
}

@MainActor final class SessionRecord {
    let id: UInt64
    let managerID: UInt64
    let session: ControllerSession
    let sink: SinkAdapter
    /// The session options as supplied (context, presentation, native_source, dispose).
    let options: mcl_session_options
    var handleReleased = false
    var inFlight = 0
    var observedQuiescent = false
    var retired = false
    var notifications: Set<UInt64> = []

    init(id: UInt64, managerID: UInt64, session: ControllerSession, sink: SinkAdapter, options: mcl_session_options) {
        self.id = id; self.managerID = managerID; self.session = session; self.sink = sink; self.options = options
    }
}

@MainActor final class NotificationRecord {
    enum State { case pending, due, firing, fired, cancelled, disposed }
    let id: UInt64
    let sessionID: UInt64
    let vtable: mcl_notification
    var state = State.pending
    init(id: UInt64, sessionID: UInt64, vtable: mcl_notification) { self.id = id; self.sessionID = sessionID; self.vtable = vtable }
}

/// A client sink. Calls are the engine's (serialized, never nested); each is a frame of the
/// manager and of its session record, so retirement waits for it to return.
@MainActor final class SinkAdapter: ControllerSink {
    let vtable: mcl_sink
    weak var manager: ManagerRecord?
    weak var record: SessionRecord?
    private var retiredOnce = false

    init(vtable: mcl_sink, manager: ManagerRecord) { self.vtable = vtable; self.manager = manager }

    private func call(_ body: () -> Int32) -> ControllerDelivery {
        guard let manager else { return .failed }
        return delivery(manager.frame(record, body))
    }

    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        var d = mcl_device(device), p = mcl_presentation(presentation)
        return call { vtable.arrival?(vtable.context, slot, slots, &d, &p) ?? MCL_DELIVERY_FAILED }
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        var s = mcl_input_state(state)
        return call { vtable.state?(vtable.context, slot, slots, &s) ?? MCL_DELIVERY_FAILED }
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        var t = mcl_touch(touch)
        return call { vtable.touch?(vtable.context, slot, &t) ?? MCL_DELIVERY_UNSUPPORTED }
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery {
        var m = mcl_motion_sample(sample)
        return call { vtable.motion?(vtable.context, slot, &m) ?? MCL_DELIVERY_UNSUPPORTED }
    }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery {
        call { vtable.battery?(vtable.context, slot, state.rawValue, percent ?? 0xFF) ?? MCL_DELIVERY_UNSUPPORTED }
    }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery {
        var a = mcl_steam_attributes(attributes)
        return call { vtable.steam_attributes?(vtable.context, slot, &a) ?? MCL_DELIVERY_UNSUPPORTED }
    }
    func releaseHeldInput() -> ControllerDelivery {
        call { vtable.release_held_input?(vtable.context) ?? MCL_DELIVERY_ACCEPTED }
    }
    func inputCleanupFailed() {
        guard let manager else { return }
        manager.frame(record) { vtable.input_cleanup_failed?(vtable.context) }
    }
    /// Once, from `Registry.sweep()` on a fresh turn.
    func retire() {
        guard !retiredOnce else { return }
        retiredOnce = true
        if let manager { manager.frame { vtable.retire?(vtable.context) } } else { vtable.retire?(vtable.context) }
    }
}

@MainActor final class FlowRecord {
    var flow: SteamControllerBluetoothFlow
    init(flow: SteamControllerBluetoothFlow) { self.flow = flow }
}
#endif
