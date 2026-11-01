import Darwin
import Foundation
import Network

/// Ephemeral stream route. Never persist numeric endpoints or interface indexes:
/// scopes and adapter indexes can change between connection attempts.
public struct HostStreamRoute: Sendable {
    public let client: HostClient
    public let address: HostAddress
    public let info: HostInfo
    public let networkInterfaceIndex: UInt32
    public let usesWiFiFallback: Bool
    public let ethernetAvailable: Bool
}

extension HostClient {
    /// Resolve on each candidate interface, then authenticate the selected
    /// numeric endpoint with the saved host pin. Common-c receives that same
    /// endpoint and interface instead of performing a second hostname lookup.
    public func preferredStreamRoute(hostID: String) async throws -> HostStreamRoute {
        let interfaces = try await HostRouteInterfaces().read()
        let candidates = HostRoutePolicy.ordered(interfaces.map {
            HostRouteCandidate(kind: $0.type == .wiredEthernet ? .ethernet : .wifi, index: UInt32($0.index))
        })
        let ethernetAvailable = candidates.contains { $0.kind == .ethernet }
        return try await HostRoutePolicy.select(candidates) { candidate in
            let interface = interfaces.first { UInt32($0.index) == candidate.index }
            let probe = HostRouteProbe(address: self.address, interface: interface)
            let endpoint = try await probe.connect()
            let alternate = try await self.authenticatedAlternate(address: endpoint.address, hostID: hostID)
            return HostStreamRoute(client: alternate.client, address: endpoint.address, info: alternate.info,
                networkInterfaceIndex: candidate.index,
                usesWiFiFallback: HostRoutePolicy.needsWiFiFallbackNotice(ethernetAvailable: ethernetAvailable, usingWiFi: endpoint.wifi),
                ethernetAvailable: ethernetAvailable)
        }
    }
}

struct HostRouteCandidate: Equatable, Sendable {
    enum Kind: Int, Sendable { case ethernet, wifi, system }
    let kind: Kind
    let index: UInt32
}

enum HostRoutePolicy {
    static func needsWiFiFallbackNotice(ethernetAvailable: Bool, usingWiFi: Bool) -> Bool {
        ethernetAvailable && usingWiFi
    }

    static func ordered(_ interfaces: [HostRouteCandidate]) -> [HostRouteCandidate] {
        var seen = Set<UInt32>()
        return interfaces.filter { $0.index > 0 && seen.insert($0.index).inserted }
            .sorted { $0.kind.rawValue < $1.kind.rawValue } + [.init(kind: .system, index: 0)]
    }

    static func select<T: Sendable>(_ candidates: [HostRouteCandidate],
        attempt: @Sendable (HostRouteCandidate) async throws -> T) async throws -> T {
        var lastError: HostError = .connectionFailed
        for candidate in candidates {
            try Task.checkCancellation()
            do {
                let result = try await attempt(candidate)
                try Task.checkCancellation()
                return result
            } catch is CancellationError { throw CancellationError() }
            catch let error as HostError {
                // A route failure permits fallback; a trust, identity, permission
                // or Keychain failure must not be hidden by another interface.
                switch error {
                case .timeout, .connectionFailed, .networkFailure: lastError = error
                default: throw error
                }
            }
        }
        throw lastError
    }
}

/// All mutable state and callbacks belong to queue. Cancellation is enqueued on
/// that same queue; completion clears handlers before resuming exactly once.
private final class HostRouteInterfaces: @unchecked Sendable {
    private let queue = DispatchQueue(label: "net.edrisil.swiftlight.route.interfaces")
    private let monitor = NWPathMonitor()
    private var continuation: CheckedContinuation<[NWInterface], Error>?
    private var finished = false
    private var cancelled = false

    func read() async throws -> [NWInterface] {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.continuation = continuation
                    if self.cancelled { self.finish(.failure(CancellationError())); return }
                    self.monitor.pathUpdateHandler = { path in
                        let usable = path.availableInterfaces.filter { $0.type == .wiredEthernet || $0.type == .wifi }
                        self.finish(.success(usable))
                    }
                    self.monitor.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 3) { self.finish(.failure(HostError.timeout)) }
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }
    private func finish(_ result: Result<[NWInterface], Error>) {
        guard !finished, let continuation else { return }
        finished = true; self.continuation = nil
        monitor.pathUpdateHandler = nil; monitor.cancel()
        continuation.resume(with: result)
    }
}

/// No HTTP request or media is sent by this reachability probe. Network.framework
/// performs interface-scoped DNS (including mDNS) and TCP address-family racing.
/// The resulting endpoint is only a candidate until pinned TLS authenticates it.
private final class HostRouteProbe: @unchecked Sendable {
    struct Endpoint: Sendable { let address: HostAddress; let wifi: Bool }
    private let address: HostAddress
    private let interface: NWInterface?
    private let queue = DispatchQueue(label: "net.edrisil.swiftlight.route.probe")
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<Endpoint, Error>?
    private var cancelled = false
    private var finished = false

    init(address: HostAddress, interface: NWInterface?) { self.address = address; self.interface = interface }
    func connect() async throws -> Endpoint {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.continuation = continuation
                    if self.cancelled { self.finish(.failure(CancellationError())); return }
                    let parameters = NWParameters.tcp
                    parameters.requiredInterface = self.interface
                    let connection = NWConnection(host: NWEndpoint.Host(self.address.host),
                        port: NWEndpoint.Port(rawValue: UInt16(self.address.httpPort))!, using: parameters)
                    self.connection = connection
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            do {
                                guard let path = connection.currentPath,
                                      case .hostPort(let host, _) = path.remoteEndpoint else { throw HostError.connectionFailed }
                                let numeric = try Self.numericHost(host)
                                // A constrained path must actually use the requested interface.
                                if let interface = self.interface {
                                    guard path.usesInterfaceType(interface.type) else { throw HostError.connectionFailed }
                                }
                                let address = try HostAddress(host: numeric, httpPort: self.address.httpPort)
                                self.finish(.success(Endpoint(address: address, wifi: path.usesInterfaceType(.wifi))))
                            } catch { self.finish(.failure(error)) }
                        case .failed, .waiting: self.finish(.failure(HostError.connectionFailed))
                        case .cancelled: self.finish(.failure(CancellationError()))
                        default: break
                        }
                    }
                    connection.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 3) { self.finish(.failure(HostError.timeout)) }
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }
    private static func numericHost(_ host: NWEndpoint.Host) throws -> String {
        let family: Int32, bytes: Data, scope: NWInterface?
        switch host {
        case .ipv4(let value): family = AF_INET; bytes = value.rawValue; scope = nil
        case .ipv6(let value): family = AF_INET6; bytes = value.rawValue; scope = value.isLinkLocal ? value.interface : nil
        default: throw HostError.connectionFailed
        }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let valid = bytes.withUnsafeBytes { inet_ntop(family, $0.baseAddress!, &text, socklen_t(text.count)) != nil }
        guard valid else { throw HostError.connectionFailed }
        let result = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return scope.map { result + "%" + $0.name } ?? result
    }
    private func finish(_ result: Result<Endpoint, Error>) {
        guard !finished, let continuation else { return }
        finished = true; self.continuation = nil
        connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        continuation.resume(with: result)
    }
}
