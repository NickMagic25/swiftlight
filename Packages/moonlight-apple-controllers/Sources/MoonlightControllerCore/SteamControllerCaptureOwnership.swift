import Foundation

/// Which stream capture owns the direct Bluetooth link, and the motion rates that capture asked
/// for. A capture acts only on its own current link: a stale capture (one that has stopped or
/// been replaced) can neither resume input, write feedback nor leave a rate for the next one.
package struct SteamControllerCaptureOwnership: Sendable {
    package private(set) var token: UUID?
    /// Rates the owner set for its links, reapplied to a link the same owner starts later.
    package private(set) var motionRates: [MotionSensor: UInt16] = [:]

    package init() {}

    package mutating func attach(_ token: UUID) {
        self.token = token
        motionRates = [:]
    }

    /// Ends `token`'s ownership. Returns false (and changes nothing) for a stale token.
    package mutating func detach(_ token: UUID) -> Bool {
        guard owns(token) else { return false }
        self.token = nil
        motionRates = [:]
        return true
    }

    package func owns(_ token: UUID) -> Bool { self.token == token }

    /// Whether `token` may act on connection `id`, given the current link's connection.
    package func admits(_ token: UUID, id: UInt64, link: UInt64?) -> Bool { owns(token) && link == id }

    /// Records a rate only after the identity check. Returns whether the caller applies it to
    /// the current link.
    package mutating func setMotionRate(_ token: UUID, id: UInt64, link: UInt64?, sensor: MotionSensor, hz: UInt16) -> Bool {
        guard admits(token, id: id, link: link) else { return false }
        motionRates[sensor] = hz
        return true
    }
}

/// The stops of captures on the shared Bluetooth link, and every decision about them: the
/// CoreBluetooth adapter only executes the returned actions.
///
/// Cleanup belongs to each capture through its links' retirement, not to whichever link is
/// current when it stops: every link a capture started is recorded with its capture and its
/// physical connection (peripheral) until that capture stops. A stop waits for every write
/// any of its links still has outstanding (configuration and restoration, on the live or a
/// draining port), even if the link was already retired (stale, a background cancel, another
/// capture's start). It completes when those writes have completed or failed, at
/// `SteamControllerRestoreDrain.seconds`, or when their connections are gone, whichever is
/// first. One peripheral's disconnect ends only the waits on that peripheral; radio off ends
/// all. A second stop of the same capture joins the first.
package struct SteamControllerCaptureStops: Sendable {
    package enum Action: Equatable, Sendable {
        /// Run every completion waiting on this capture's stop.
        case complete(UUID)
        case scheduleDeadline(UUID)
        case cancelDeadline(UUID)
    }
    package struct Wait: Equatable, Sendable {
        package let peripheral: UUID
        package var writes: Int
    }
    /// Links not yet accounted to a stop: connection id → (capture, peripheral).
    package private(set) var links: [UInt64: (capture: UUID, peripheral: UUID)] = [:]
    /// Stopping captures: the outstanding writes they wait for, per connection.
    package private(set) var pending: [UUID: [UInt64: Wait]] = [:]

    package init() {}

    package func stopping(_ token: UUID) -> Bool { pending[token] != nil }

    /// `capture` started link `connection` on `peripheral`.
    package mutating func linkStarted(_ connection: UInt64, capture: UUID, peripheral: UUID) {
        links[connection] = (capture, peripheral)
    }

    /// `token` stops (after restoring its current link, if it still had one). `outstanding`
    /// counts the writes a connection still has on every port that can complete them.
    /// Returns nothing when this joins a stop already waiting.
    package mutating func stop(_ token: UUID, outstanding: (UInt64) -> Int) -> [Action] {
        guard pending[token] == nil else { return [] }
        var waits: [UInt64: Wait] = [:]
        for (connection, owner) in links where owner.capture == token {
            links[connection] = nil
            let writes = outstanding(connection)
            if writes > 0 { waits[connection] = Wait(peripheral: owner.peripheral, writes: writes) }
        }
        guard !waits.isEmpty else { return [.complete(token)] }
        pending[token] = waits
        return [.scheduleDeadline(token)]
    }

    /// A write issued by connection `owner` completed, successfully or not.
    package mutating func writeCompleted(owner: UInt64?) -> [Action] {
        guard let owner, let token = pending.first(where: { $0.value[owner] != nil })?.key else { return [] }
        pending[token]![owner]!.writes -= 1
        if pending[token]![owner]!.writes <= 0 { pending[token]![owner] = nil }
        return pending[token]!.isEmpty ? finish(token) : []
    }

    /// The stop's deadline passed.
    package mutating func deadline(_ token: UUID) -> [Action] { finish(token) }

    /// `peripheral`'s connection went away: its writes can no longer complete. Other
    /// peripherals' waits are untouched.
    package mutating func connectionEnded(peripheral: UUID) -> [Action] {
        links = links.filter { $0.value.peripheral != peripheral }
        var actions: [Action] = []
        for token in pending.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            pending[token] = pending[token]!.filter { $0.value.peripheral != peripheral }
            if pending[token]!.isEmpty { actions += finish(token) }
        }
        return actions
    }

    /// The radio went off or reset: every connection is gone.
    package mutating func allConnectionsEnded() -> [Action] {
        links = [:]
        return pending.keys.sorted { $0.uuidString < $1.uuidString }.flatMap { finish($0) }
    }

    private mutating func finish(_ token: UUID) -> [Action] {
        guard pending.removeValue(forKey: token) != nil else { return [] }
        return [.cancelDeadline(token), .complete(token)]
    }
}
