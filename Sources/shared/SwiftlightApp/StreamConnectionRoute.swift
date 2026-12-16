import Foundation
import MoonlightGameStreamHost
import SwiftlightCore
import SwiftlightTransport

/// Per-attempt endpoint and authenticated information. Library/control clients
/// and SavedHost persistence remain owned by their existing coordinators.
struct StreamConnectionRoute: Sendable {
    let client: HostClient
    let address: HostAddress
    let info: HostInfo
    /// Prefer Ethernet with an authenticated wired route: every stream socket is bound here.
    let boundInterface: BoundInterface?
    /// Resolver order for the transport's own name resolution of `address`.
    let resolverOrder: RouteSelectionPolicy
    let preparation: RoutePreparation

    /// Prefer Ethernet found a wired interface but could not select a wired route, so this
    /// attempt uses the saved address with no interface binding: the system's ordinary route,
    /// which may itself be Ethernet. The caller tells the person once for this attempt.
    var usesOrdinaryRouteDespiteEthernet: Bool {
        preparation.wiredOutcome == .unreachable || preparation.wiredOutcome == .notAuthenticated
    }

    /// Says only that the preferred Ethernet route was not used and the device's normal routing
    /// is: no other adapter, absence of Ethernet or final interface is observed.
    static let ethernetFallbackNotice = "Swiftlight couldn’t select the preferred Ethernet connection, so this stream uses your device’s normal connection."
    /// The connecting status for the same attempt (iPhone/iPad).
    static let ethernetFallbackStatus = "Connecting over your normal connection"

    /// At most this many reachable wired addresses are authenticated before falling back.
    static let wiredAuthenticationLimit = 3

    typealias Probe = @Sendable (_ host: String, _ port: Int) async throws -> WiredProbeResult
    typealias Authenticate = @Sendable (_ client: HostClient, _ address: HostAddress, _ hostID: String) async throws
        -> (client: HostClient, info: HostInfo)
    typealias ServerInfo = @Sendable (_ client: HostClient) async throws -> HostInfo

    static func resolve(client: HostClient, hostID: String, preference: NetworkPreference,
                        plan: StreamRoutePlan? = nil,
                        probe: Probe = { try await WiredRouteProbe.run(host: $0, port: $1) },
                        authenticate: Authenticate = { try await $0.authenticatedAlternate(address: $1, hostID: $2) },
                        serverInfo: ServerInfo = { try await $0.serverInfo() }) async throws -> StreamConnectionRoute {
        try Task.checkCancellation()
        let plan = plan ?? StreamRoutePlan(preference: preference)
        let kind = RoutePreparation.Preference(preference)
        if let raw = plan.testEndpoint {
            // Debug-only explicit override: the exact pin, host ID and paired checks still apply.
            let address = try HostAddress(raw)
            let alternate = try await authenticate(client, address, hostID)
            try Task.checkCancellation()
            return StreamConnectionRoute(client: alternate.client, address: address, info: alternate.info, boundInterface: nil,
                resolverOrder: plan.resolverOrder,
                preparation: RoutePreparation(preference: kind, endpoint: .testOverride, resolverOrder: plan.resolverOrder))
        }
        let saved = await client.address
        var wiredOutcome: RoutePreparation.WiredOutcome?
        var reachable: Int?, tried: Int?
        if plan.bindsWiredInterface {
            switch try await probe(saved.host, saved.httpPort) {
            case .noWiredInterface:
                wiredOutcome = .noWiredInterface
            case .unreachable:
                wiredOutcome = .unreachable; reachable = 0; tried = 0
            case .reachable(let routes):
                reachable = routes.count; tried = 0
                for route in routes.prefix(wiredAuthenticationLimit) {
                    try Task.checkCancellation()
                    // The saved custom HTTP port is kept; the HTTPS port is rediscovered.
                    guard let address = try? HostAddress(host: route.address, httpPort: saved.httpPort) else { continue }
                    tried = (tried ?? 0) + 1
                    do {
                        // Reachability is not identity: only the exact pin, host ID and
                        // paired state of the saved host accept this endpoint.
                        let alternate = try await authenticate(client, address, hostID)
                        try Task.checkCancellation()
                        return StreamConnectionRoute(client: alternate.client, address: address, info: alternate.info,
                            boundInterface: route.interface, resolverOrder: plan.resolverOrder,
                            preparation: RoutePreparation(preference: kind, endpoint: .boundWired, resolverOrder: plan.resolverOrder,
                                wiredOutcome: .bound, wiredRoutesReachable: reachable, wiredRoutesTried: tried))
                    } catch {
                        try Task.checkCancellation()
                        if error is CancellationError { throw error }
                        // A refused alternate is not this host over that route: try the next.
                    }
                }
                wiredOutcome = .notAuthenticated
            }
        }
        let info = try await serverInfo(client)
        try Task.checkCancellation()
        guard info.id == hostID else { throw HostError.identityChanged }
        return StreamConnectionRoute(client: client, address: saved, info: info, boundInterface: nil,
            resolverOrder: plan.resolverOrder,
            preparation: RoutePreparation(preference: kind, endpoint: .saved, resolverOrder: plan.resolverOrder,
                wiredOutcome: wiredOutcome, wiredRoutesReachable: reachable, wiredRoutesTried: tried))
    }
}

extension RoutePreparation.Preference {
    init(_ preference: NetworkPreference) {
        switch preference {
        case .automatic: self = .automatic
        case .preferEthernet: self = .preferEthernet
        case .preferIPv4: self = .preferIPv4
        }
    }
}
