import Foundation

/// Which CoreBluetooth callbacks belong to the current connection attempt.
///
/// Cancellation is asynchronous (Apple: `cancelPeripheralConnection(_:)` is nonblocking), so
/// callbacks from a cancelled or replaced attempt can still arrive, including for the same
/// peripheral after a retry. CoreBluetooth delivers one peripheral's callbacks in order, so:
/// - a disconnect or connect failure that follows our own cancel, before that peripheral's next
///   connect, is the cancel completing and is not reported to the flow;
/// - GATT discovery, notifications and reads/writes are admitted only for the peripheral the flow
///   owns *and* whose current connection was accepted after the latest cancel.
public struct SteamControllerBluetoothOwnership: Equatable, Sendable {
    public init() {}
    /// The peripheral whose current connection was accepted for the flow's attempt.
    public private(set) var connected: UUID?
    /// Peripherals we cancelled whose disconnect has not been seen yet.
    private var cancelling: Set<UUID> = []

    public mutating func cancel(_ id: UUID) {
        cancelling.insert(id)
        if connected == id { connected = nil }
    }

    /// `didConnect`. True when the connection belongs to the flow's attempt; otherwise the caller
    /// cancels it (which is recorded here so its disconnect stays private).
    public mutating func didConnect(_ id: UUID, owner: UUID?) -> Bool {
        // In-order delivery: an earlier cancel of this peripheral has completed (or produced no callback).
        cancelling.remove(id)
        guard owner == id else { cancel(id); return false }
        connected = id
        return true
    }

    /// `didDisconnectPeripheral` or `didFailToConnect`. True when the flow should hear it.
    public mutating func ended(_ id: UUID) -> Bool {
        if cancelling.remove(id) != nil { return false }
        if connected == id { connected = nil }
        return true
    }

    /// Discovery, notifications and GATT completions.
    public func admits(_ id: UUID, owner: UUID?) -> Bool { connected == id && owner == id }
}

/// Bounds the controller restoration that must reach a peripheral before we disconnect it:
/// every stop/settings write completes (or fails), or the deadline passes, whichever is first.
public struct SteamControllerRestoreDrain: Equatable, Sendable {
    public static let seconds: TimeInterval = 0.5
    public let peripheral: UUID
    public private(set) var remaining: Int
    public let deadline: TimeInterval

    public init(peripheral: UUID, writes: Int, now: TimeInterval) {
        self.peripheral = peripheral
        remaining = max(0, writes)
        deadline = now + Self.seconds
    }

    /// A Connect for the same controller arrived while restoring (QA RQ1): it waits for the
    /// drain, so the restoration is never cut short by an immediate retry.
    public private(set) var connectAfter = false

    public enum Action: Equatable, Sendable { case cancel(UUID), connect(UUID) }

    public var finished: Bool { remaining == 0 }
    /// One restoration write completed, successfully or not.
    public mutating func completed() { remaining = max(0, remaining - 1) }
    public func expired(now: TimeInterval) -> Bool { now >= deadline }
    public mutating func connectRequested() { connectAfter = true }
    public mutating func connectWithdrawn() { connectAfter = false }

    /// What to do once every write completed or the deadline passed: disconnect, then connect
    /// again only if the retry still belongs to the flow's current attempt.
    public func finish(owner: UUID?) -> [Action] {
        connectAfter && owner == peripheral ? [.cancel(peripheral), .connect(peripheral)] : [.cancel(peripheral)]
    }
}

/// The adapter's restoration drains, one per controller, and every decision about them: the
/// CoreBluetooth adapter only executes the returned actions. A drain owns its controller's
/// disconnect until its writes complete (or fail) or its deadline passes; a Connect, Cancel or
/// replacement in the meantime never disconnects early (QA RQ1, Q1).
public struct SteamControllerRestoreDrains: Sendable {
    public init() {}
    public enum Action: Equatable, Sendable {
        case disconnect(UUID)
        case connect(UUID)
        case scheduleDeadline(UUID)
        case cancelDeadline(UUID)
    }
    public private(set) var drains: [UUID: SteamControllerRestoreDrain] = [:]

    public func draining(_ id: UUID) -> Bool { drains[id] != nil }

    /// The flow asks to connect `id`. While it drains, the connect waits for the drain's end.
    public mutating func connect(_ id: UUID) -> [Action] {
        guard drains[id] != nil else { return [.connect(id)] }
        drains[id]?.connectRequested()
        return []
    }

    /// The flow cancels `id`. `pendingWrites` is the live link's outstanding restoration writes
    /// (nil when `id` has no live link). An existing drain keeps its disconnect; only the
    /// deferred retry is withdrawn.
    public mutating func cancel(_ id: UUID, pendingWrites: Int?, now: TimeInterval) -> [Action] {
        if drains[id] != nil {
            drains[id]?.connectWithdrawn()
            return []
        }
        if let writes = pendingWrites, writes > 0 {
            drains[id] = SteamControllerRestoreDrain(peripheral: id, writes: writes, now: now)
            return [.scheduleDeadline(id)]
        }
        return [.disconnect(id)]
    }

    /// A write of the drained link completed or failed.
    public mutating func writeCompleted(_ id: UUID, owner: UUID?) -> [Action] {
        guard drains[id] != nil else { return [] }
        drains[id]?.completed()
        return drains[id]!.finished ? finish(id, owner: owner) : []
    }

    /// The drain's deadline passed.
    public mutating func deadline(_ id: UUID, owner: UUID?) -> [Action] { finish(id, owner: owner) }

    /// The controller disconnected by itself: nothing left to drain.
    public mutating func disconnected(_ id: UUID) -> [Action] {
        drains.removeValue(forKey: id) == nil ? [] : [.cancelDeadline(id)]
    }

    /// The radio went off or reset: every connection is gone.
    public mutating func reset() -> [Action] {
        defer { drains = [:] }
        return drains.keys.sorted { $0.uuidString < $1.uuidString }.map { .cancelDeadline($0) }
    }

    private mutating func finish(_ id: UUID, owner: UUID?) -> [Action] {
        guard let drain = drains.removeValue(forKey: id) else { return [] }
        return [.cancelDeadline(id)] + drain.finish(owner: owner).map {
            switch $0 {
            case .cancel(let id): .disconnect(id)
            case .connect(let id): .connect(id)
            }
        }
    }
}
