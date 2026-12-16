import CStreamBridge
import Foundation

/// The order in which the stream's name resolution tests the host's addresses.
///
/// `wiredFirst` is experimental. When a start uses it, each address the resolver returns
/// is classified by the interface its route would leave through: the address's IPv6 scope,
/// or the source address the system route picks for it, found with a UDP connect that sends
/// nothing. Addresses leaving through a wired interface are TCP-tested first, then the
/// rest, each group in resolver order. The existing tests, timeouts and first-success rule
/// still decide, so with no reachable wired address the start falls back to the other
/// addresses automatically. It does not bind sockets to an interface: an address the
/// system routes over Wi-Fi stays on Wi-Fi.
public enum RouteSelectionPolicy: String, Encodable, Equatable, Sendable {
    case systemOrder
    case wiredFirst

    var native: UInt8 {
        switch self {
        case .systemOrder: UInt8(SF_ROUTE_POLICY_SYSTEM_ORDER)
        case .wiredFirst: UInt8(SF_ROUTE_POLICY_WIRED_FIRST)
        }
    }

    /// Debug builds use `wiredFirst` only when the launch environment sets
    /// `SWIFTLIGHT_ROUTE_POLICY=wired-first`. Release builds always use `systemOrder`
    /// until runtime evidence supports changing the default.
    public static func requested(environment: [String: String] = ProcessInfo.processInfo.environment) -> RouteSelectionPolicy {
        #if DEBUG
        environment["SWIFTLIGHT_ROUTE_POLICY"] == "wired-first" ? .wiredFirst : .systemOrder
        #else
        .systemOrder
        #endif
    }
}
