import Foundation

/// The connection status a client presents for one native Steam Controller. The consuming
/// application owns all wording and layout. The S-numbers name the states of Swiftlight's
/// controller page design (S0–S15); S14 (GameController-only) is decided by that view, not here.
public enum SteamControllerBluetoothDisplay: Equatable, Sendable {
    case permissionNotAsked                 // S0
    case notConnected                       // S1
    case looking                            // S2
    case choosing(count: Int)               // S3
    case connecting                         // S4
    case connected(vibrationStopped: Bool)  // S5, S15
    case reconnecting                       // S6
    case notFound                           // S7
    case couldNotConnect                    // S8
    case disconnectedByUser                 // S9
    case bluetoothOff                       // S10
    case denied                             // S11
    case restricted                         // S12
    case unsupported                        // S13
}

/// The CoreBluetooth connection flow for one native Steam Controller, as a pure state machine.
/// It never creates the manager (which may prompt) unless the user tapped Connect or Bluetooth is
/// already allowed. After an explicit Disconnect it makes no automatic attempt until the next Connect.
/// Peripheral identifiers are opaque values here and are never shown or logged.
public struct SteamControllerBluetoothFlow: Equatable, Sendable {
    public enum Authorization: Equatable, Sendable { case notDetermined, allowed, denied, restricted }
    public enum Power: Equatable, Sendable { case unknown, on, off, unsupported }
    public enum Phase: Equatable, Sendable {
        case idle
        case looking(quiet: Bool, scanning: Bool, found: [UUID])
        case choosing([UUID])
        case connecting(UUID, quiet: Bool)
        case ready(UUID, vibrationStopped: Bool)
        case reconnecting(UUID)
        case notFound, couldNotConnect
    }
    public enum Event: Equatable, Sendable {
        case connectTapped, cancelTapped, disconnectTapped, chose(UUID)
        case managerState(Power, Authorization)
        /// Already connected Steam peripherals (and, for a quiet attempt, the remembered one).
        case retrieved([UUID])
        case discovered(UUID), choiceDue, scanEnded
        case firstInput(UUID), connectFailed(UUID), disconnected(UUID), pairingTimeout(UUID), reconnectWindowEnded(UUID)
        case outputRetired
        /// The current `CBManager.authorization`, read before acting (it can change in Settings
        /// while the app runs, and no manager callback reports it when no manager exists).
        case authorization(Authorization)
        /// Foreground or a stream start: quietly reconnect a remembered controller.
        case becameActive, streamStarting
        /// The scene entered the background. Transient inactivity (such as iOS's pairing alert)
        /// is not this event and changes nothing.
        case enteredBackground
    }
    public enum Command: Equatable, Sendable {
        case createManager
        case retrieve(quiet: Bool)
        case scan, stopScan
        case scheduleChoice
        case connect(UUID), cancelConnection(UUID)
        case schedulePairingTimeout(UUID), scheduleReconnectWindow(UUID)
        case remember(UUID)
        case setUserDisconnected(Bool)
    }

    public static let scanSeconds: TimeInterval = 20
    /// After the first scan result, wait briefly for others before choosing automatically.
    public static let choiceSeconds: TimeInterval = 1.5
    /// Tunable default from the design: connected but no input yet means pairing is still pending.
    public static let pairingSeconds: TimeInterval = 30
    public static let reconnectSeconds: TimeInterval = 30

    public private(set) var authorization: Authorization
    public private(set) var power: Power = .unknown
    public private(set) var managerCreated = false
    public private(set) var phase: Phase = .idle
    public private(set) var remembered: UUID?
    public private(set) var userDisconnected: Bool
    /// The app is in the foreground (or a stream is starting). Bluetooth work starts only then:
    /// a late manager or radio callback after backgrounding never restarts retrieval or a
    /// connection.
    public private(set) var foreground = false
    /// An attempt waiting for the manager to power on.
    private var pending: (quiet: Bool, Void)?

    public static func == (a: Self, b: Self) -> Bool {
        a.authorization == b.authorization && a.foreground == b.foreground && a.power == b.power && a.managerCreated == b.managerCreated
            && a.phase == b.phase && a.remembered == b.remembered && a.userDisconnected == b.userDisconnected
            && a.pending?.quiet == b.pending?.quiet
    }

    public init(authorization: Authorization, remembered: UUID?, userDisconnected: Bool) {
        self.authorization = authorization
        self.remembered = remembered
        self.userDisconnected = userDisconnected
    }

    public var display: SteamControllerBluetoothDisplay {
        switch authorization {
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined where !managerCreated && phase == .idle: return .permissionNotAsked
        default: break
        }
        if power == .unsupported { return .unsupported }
        if power == .off { return .bluetoothOff }
        switch phase {
        case .idle: return userDisconnected ? .disconnectedByUser : .notConnected
        case .looking(let quiet, _, _): return quiet ? (userDisconnected ? .disconnectedByUser : .notConnected) : .looking
        case .choosing(let ids): return .choosing(count: ids.count)
        case .connecting(_, let quiet): return quiet ? .reconnecting : .connecting
        case .ready(_, let stopped): return .connected(vibrationStopped: stopped)
        case .reconnecting: return .reconnecting
        case .notFound: return .notFound
        case .couldNotConnect: return .couldNotConnect
        }
    }

    /// The peripheral the app owns a connection to (or is connecting to).
    public var peripheral: UUID? {
        switch phase {
        case .connecting(let id, _), .ready(let id, _), .reconnecting(let id): id
        default: nil
        }
    }

    public mutating func handle(_ event: Event) -> [Command] {
        switch event {
        case .connectTapped:
            foreground = true
            guard authorization != .denied, authorization != .restricted, power != .unsupported else { return [] }
            switch phase {
            case .looking(false, _, _), .choosing, .connecting(_, false), .ready: return []
            default: break
            }
            var commands = cancelCurrent()
            if userDisconnected { userDisconnected = false; commands.append(.setUserDisconnected(false)) }
            return commands + begin(quiet: false)

        case .streamStarting, .becameActive:
            foreground = true
            guard authorization == .allowed, remembered != nil, !userDisconnected, phase == .idle || phase == .notFound
                || phase == .couldNotConnect else { return [] }
            return begin(quiet: true)

        case .enteredBackground:
            foreground = false
            // The design releases the link in the background and adds no background mode: every
            // scan, choice and connection ends, including one waiting for the manager to start.
            pending = nil
            let commands = cancelCurrent()
            switch phase {
            case .looking, .choosing, .connecting, .ready, .reconnecting: phase = .idle
            default: break
            }
            return commands

        case .authorization(let current):
            guard current != authorization else { return [] }
            authorization = current
            guard current == .denied || current == .restricted else { return [] }
            pending = nil
            let commands = cancelCurrent()
            if phase != .notFound && phase != .couldNotConnect { phase = .idle }
            return commands

        case .managerState(let newPower, let newAuthorization):
            let wasOn = managerCreated && power == .on
            managerCreated = true
            power = newPower; authorization = newAuthorization
            guard newPower == .on, newAuthorization != .denied, newAuthorization != .restricted else {
                // Off, resetting, unknown or unsupported: the adapter has dropped every
                // connection, so no attempt or link survives. The intent (remembered, not
                // disconnected) is kept for when the radio returns.
                switch phase {
                case .looking, .choosing, .connecting, .ready, .reconnecting: phase = .idle
                default: break
                }
                if newAuthorization == .denied || newAuthorization == .restricted || newPower == .unsupported { pending = nil }
                return []
            }
            if let attempt = pending {
                pending = nil
                guard foreground else { return [] }
                phase = .looking(quiet: attempt.quiet, scanning: false, found: [])
                return [.retrieve(quiet: attempt.quiet)]
            }
            // Powered on again after being off or reset: return to the previous intent.
            guard foreground, !wasOn, phase == .idle, authorization == .allowed, remembered != nil, !userDisconnected else { return [] }
            return begin(quiet: true)

        case .retrieved(let ids):
            guard case .looking(let quiet, false, _) = phase else { return [] }
            let unique = ids.reduce(into: [UUID]()) { if !$0.contains($1) { $0.append($1) } }
            if unique.count == 1 { return connect(unique[0], quiet: quiet) }
            if unique.count > 1 {
                if quiet, let remembered, unique.contains(remembered) { return connect(remembered, quiet: true) }
                if quiet { phase = .idle; return [] }
                phase = .choosing(unique); return []
            }
            phase = .looking(quiet: quiet, scanning: true, found: [])
            return [.scan]

        case .discovered(let id):
            guard case .looking(let quiet, true, let found) = phase, !found.contains(id) else { return [] }
            if quiet, id == remembered { phase = .looking(quiet: true, scanning: true, found: found); return [.stopScan] + connect(id, quiet: true) }
            phase = .looking(quiet: quiet, scanning: true, found: found + [id])
            return found.isEmpty && !quiet ? [.scheduleChoice] : []

        case .choiceDue:
            guard case .looking(false, true, let found) = phase, !found.isEmpty else { return [] }
            if found.count == 1 { return [.stopScan] + connect(found[0], quiet: false) }
            phase = .choosing(found)
            return [.stopScan]

        case .scanEnded:
            guard case .looking(let quiet, true, let found) = phase else { return [] }
            if quiet { phase = .idle; return [] } // A background attempt never shows a failure.
            if found.count == 1 { return connect(found[0], quiet: false) }
            phase = found.isEmpty ? .notFound : .choosing(found)
            return []

        case .chose(let id):
            guard case .choosing(let ids) = phase, ids.contains(id) else { return [] }
            return connect(id, quiet: false)

        case .firstInput(let id):
            switch phase {
            case .connecting(id, _), .reconnecting(id):
                phase = .ready(id, vibrationStopped: false)
                guard remembered != id else { return [] }
                remembered = id
                return [.remember(id)]
            default: return []
            }

        case .pairingTimeout(let id):
            guard case .connecting(id, let quiet) = phase else { return [] }
            phase = quiet ? .idle : .couldNotConnect
            return [.cancelConnection(id)]

        case .connectFailed(let id):
            switch phase {
            case .connecting(id, let quiet):
                phase = quiet ? .idle : .couldNotConnect
                return []
            case .reconnecting(id): return [.connect(id)]
            default: return []
            }

        case .disconnected(let id):
            switch phase {
            case .ready(id, _) where !userDisconnected:
                phase = .reconnecting(id)
                // A pending connect has no timeout in CoreBluetooth; the window bounds it.
                return [.connect(id), .scheduleReconnectWindow(id)]
            case .connecting(id, let quiet):
                phase = quiet ? .idle : .couldNotConnect
                return []
            case .reconnecting(id): return [.connect(id)]
            default: return []
            }

        case .reconnectWindowEnded(let id):
            guard case .reconnecting(id) = phase else { return [] }
            phase = .notFound
            return [.cancelConnection(id)]

        case .outputRetired:
            if case .ready(let id, false) = phase { phase = .ready(id, vibrationStopped: true) }
            return []

        case .disconnectTapped:
            var commands = cancelCurrent()
            phase = .idle
            if !userDisconnected { userDisconnected = true; commands.append(.setUserDisconnected(true)) }
            return commands

        case .cancelTapped:
            switch phase {
            case .reconnecting, .connecting(_, true):
                // Cancel while reconnecting (after a loss, or a quiet foreground/stream-start
                // reconnect shown as Reconnecting) stops retrying: Disconnected by user (S6 → S9).
                return handle(.disconnectTapped)
            case .looking(false, _, _), .choosing, .connecting(_, false):
                let commands = cancelCurrent()
                phase = .idle
                return commands
            default: return []
            }
        }
    }

    private mutating func begin(quiet: Bool) -> [Command] {
        if !managerCreated {
            pending = (quiet, ())
            if !quiet { phase = .looking(quiet: false, scanning: false, found: []) }
            return [.createManager]
        }
        guard power == .on else {
            pending = (quiet, ())
            if !quiet { phase = .looking(quiet: false, scanning: false, found: []) }
            return []
        }
        phase = .looking(quiet: quiet, scanning: false, found: [])
        return [.retrieve(quiet: quiet)]
    }

    private mutating func connect(_ id: UUID, quiet: Bool) -> [Command] {
        phase = .connecting(id, quiet: quiet)
        return [.connect(id), .schedulePairingTimeout(id)]
    }

    private mutating func cancelCurrent() -> [Command] {
        pending = nil
        switch phase {
        case .looking(_, true, _): return [.stopScan]
        case .connecting(let id, _), .ready(let id, _), .reconnecting(let id): return [.cancelConnection(id)]
        default: return []
        }
    }
}
