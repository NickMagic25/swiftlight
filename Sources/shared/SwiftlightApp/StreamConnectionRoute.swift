import Foundation
import SwiftlightHost

/// Per-attempt endpoint and authenticated information. Library/control clients
/// and SavedHost persistence remain owned by their existing coordinators.
struct StreamConnectionRoute: Sendable {
    let client: HostClient
    let address: HostAddress
    let info: HostInfo
    var networkInterfaceIndex: UInt32 = 0
    var usesWiFiFallback = false
    var ethernetAvailable = false

    static func resolve(client: HostClient, hostID: String) async throws -> StreamConnectionRoute {
        try Task.checkCancellation()
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["SWIFTLIGHT_TEST_STREAM_HOST"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let address = try HostAddress(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            let alternate = try await client.authenticatedAlternate(address: address, hostID: hostID)
            try Task.checkCancellation()
            return StreamConnectionRoute(client: alternate.client, address: address, info: alternate.info)
        }
        #endif
        let route = try await client.preferredStreamRoute(hostID: hostID)
        try Task.checkCancellation()
        return StreamConnectionRoute(client: route.client, address: route.address, info: route.info,
            networkInterfaceIndex: route.networkInterfaceIndex, usesWiFiFallback: route.usesWiFiFallback,
            ethernetAvailable: route.ethernetAvailable)
    }
}
