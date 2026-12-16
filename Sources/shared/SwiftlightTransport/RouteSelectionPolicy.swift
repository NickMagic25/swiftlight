import CStreamBridge
import Foundation
import SwiftlightCore

/// The order in which the stream's name resolution tests the host's addresses.
///
/// `ipv4First` TCP-tests the resolver's IPv4 addresses first, then the rest, each group
/// in resolver order; IPv6 stays a fallback. It changes address-family priority only,
/// not the interface.
///
/// `wiredFirst` is a Debug-only experiment. When a start uses it, each address the
/// resolver returns is classified by the interface its route would leave through: the
/// address's IPv6 scope, or the source address the system route picks for it, found with
/// a UDP connect that sends nothing. Addresses leaving through a wired interface are
/// TCP-tested first, then the rest, each group in resolver order. It does not bind
/// sockets to an interface: an address the system routes over Wi-Fi stays on Wi-Fi.
///
/// In every policy the existing tests, timeouts and first-success rule still decide.
public enum RouteSelectionPolicy: String, Encodable, Equatable, Sendable {
    case systemOrder
    case wiredFirst
    case ipv4First

    var native: UInt8 {
        switch self {
        case .systemOrder: UInt8(SF_ROUTE_POLICY_SYSTEM_ORDER)
        case .wiredFirst: UInt8(SF_ROUTE_POLICY_WIRED_FIRST)
        case .ipv4First: UInt8(SF_ROUTE_POLICY_IPV4_FIRST)
        }
    }

    init(native: UInt8) {
        switch native {
        case UInt8(SF_ROUTE_POLICY_WIRED_FIRST): self = .wiredFirst
        case UInt8(SF_ROUTE_POLICY_IPV4_FIRST): self = .ipv4First
        default: self = .systemOrder
        }
    }
}

/// One stream's route decisions, from the saved `NetworkPreference` and, in Debug
/// builds only, explicit launch-environment test overrides. Overrides never change the
/// saved preference.
///
/// Precedence (Debug):
/// 1. `SWIFTLIGHT_TEST_STREAM_HOST` replaces endpoint selection for every preference: the
///    stream uses that authenticated alternate endpoint with no interface binding.
/// 2. `SWIFTLIGHT_ROUTE_POLICY` (`system-order`, `wired-first` or `ipv4-first`) replaces
///    the resolver order of any start that resolves a name, including a Prefer Ethernet
///    start that fell back to the ordinary route.
/// 3. Otherwise the preference decides.
///
/// Release builds ignore both variables.
public struct StreamRoutePlan: Equatable, Sendable {
    /// Debug-only alternate endpoint (`SWIFTLIGHT_TEST_STREAM_HOST`), when set.
    public let testEndpoint: String?
    /// Resolver order for a start that resolves a name.
    public let resolverOrder: RouteSelectionPolicy
    /// Probe wired interfaces and bind the stream to a reachable one.
    public let bindsWiredInterface: Bool

    public init(preference: NetworkPreference, environment: [String: String] = ProcessInfo.processInfo.environment) {
        #if DEBUG
        self.init(preference: preference, environment: environment, allowsTestOverrides: true)
        #else
        self.init(preference: preference, environment: environment, allowsTestOverrides: false)
        #endif
    }

    /// `allowsTestOverrides` is true only in Debug builds; tests set it to check both.
    public init(preference: NetworkPreference, environment: [String: String], allowsTestOverrides: Bool) {
        let endpoint = allowsTestOverrides
            ? environment["SWIFTLIGHT_TEST_STREAM_HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        testEndpoint = endpoint?.isEmpty == false ? endpoint : nil
        let preferred: RouteSelectionPolicy = preference == .preferIPv4 ? .ipv4First : .systemOrder
        let overridden: RouteSelectionPolicy? = switch allowsTestOverrides ? environment["SWIFTLIGHT_ROUTE_POLICY"] : nil {
        case "system-order": .systemOrder
        case "wired-first": .wiredFirst
        case "ipv4-first": .ipv4First
        default: nil
        }
        resolverOrder = overridden ?? preferred
        bindsWiredInterface = preference == .preferEthernet && testEndpoint == nil
    }
}

/// A wired interface identity for one stream's sockets. The name and index are
/// rechecked by each socket; neither is ever written to diagnostics.
public struct BoundInterface: Equatable, Sendable {
    public let index: UInt32
    public let name: String
    public init?(index: UInt32, name: String) {
        guard index != 0, !name.isEmpty, name.utf8.count < Int(SF_INTERFACE_NAME_SIZE), !name.utf8.contains(0) else { return nil }
        self.index = index; self.name = name
    }
}

/// A host address reachable over one wired interface, found by `WiredRouteProbe`.
public struct WiredRoute: Equatable, Sendable {
    /// Numeric host; a scoped IPv6 address keeps its `%interface` suffix.
    public let address: String
    public let interface: BoundInterface
    public let isIPv6: Bool
    public init(address: String, interface: BoundInterface, isIPv6: Bool) {
        self.address = address; self.interface = interface; self.isIPv6 = isIPv6
    }
}

public enum WiredProbeResult: Equatable, Sendable {
    /// No up, running wired interface with an address.
    case noWiredInterface
    /// A wired interface exists but no bound TCP connect reached the host (or it did not resolve).
    case unreachable
    /// Routes in resolver order, then interface order, one per address.
    case reachable([WiredRoute])
}

/// Bounded, cancellable wired reachability check (`sf_wired_route_probe`). A successful
/// connect proves TCP reachability over that interface only, never the host's identity.
public enum WiredRouteProbe {
    public static let defaultTimeout: Duration = .milliseconds(1000)

    public static func run(host: String, port: Int, timeout: Duration = defaultTimeout) async throws -> WiredProbeResult {
        try Task.checkCancellation()
        guard let port = UInt16(exactly: port), port != 0, !host.isEmpty else { throw TransportError.invalidConfiguration }
        let parts = timeout.components
        let milliseconds = Int32(clamping: parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
        guard let cancel = sf_probe_cancel_create() else { throw TransportError.invalidConfiguration }
        let token = ProbeCancel(cancel)
        let task = Task.detached(priority: .userInitiated) { () -> SFWiredProbe in
            var result = SFWiredProbe()
            host.withCString { sf_wired_route_probe($0, port, max(1, milliseconds), token.pointer, &result) }
            return result
        }
        let raw = await withTaskCancellationHandler { await task.value } onCancel: { token.signal() }
        try Task.checkCancellation()
        return try interpret(raw)
    }

    static func interpret(_ raw: SFWiredProbe) throws -> WiredProbeResult {
        switch raw.result {
        case UInt8(SF_WIRED_PROBE_NO_INTERFACE): return .noWiredInterface
        case UInt8(SF_WIRED_PROBE_UNREACHABLE), UInt8(SF_WIRED_PROBE_RESOLVE_FAILED): return .unreachable
        case UInt8(SF_WIRED_PROBE_CANCELLED): throw CancellationError()
        case UInt8(SF_WIRED_PROBE_REACHABLE): break
        default: throw TransportError.invalidConfiguration
        }
        var routes = raw.routes_found
        let count = min(Int(raw.routes), Int(SF_WIRED_ROUTE_MAX))
        let list: [WiredRoute] = withUnsafeBytes(of: &routes) { buffer in
            let all = buffer.bindMemory(to: SFWiredRoute.self)
            return (0..<count).compactMap { index in
                var route = all[index]
                let address = withUnsafeBytes(of: &route.address) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                let name = withUnsafeBytes(of: &route.interface_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                guard !address.isEmpty, let interface = BoundInterface(index: route.interface_index, name: name) else { return nil }
                return WiredRoute(address: address, interface: interface, isIPv6: route.family == 6)
            }
        }
        return list.isEmpty ? .unreachable : .reachable(list)
    }
}

/// Owns the native cancel token until both the probe and any cancellation are done.
private final class ProbeCancel: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    func signal() { sf_probe_cancel_signal(pointer) }
    deinit { sf_probe_cancel_destroy(pointer) }
}
