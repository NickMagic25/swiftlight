import Foundation
import SwiftlightCore
import SwiftlightTransport
import Testing
@testable import SwiftlightApp
@testable import MoonlightGameStreamHost

/// Route selection with the native probe and HTTPS authentication substituted. These
/// seams decide only what the probe and pinned alternate report; physical wired
/// reachability and socket binding are covered by the native loopback harness.
struct StreamConnectionRouteTests {
    private static let hostID = "fixture-host"

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _probes: [String] = [], _authenticated: [String] = [], _serverInfo = 0
        var probes: [String] { lock.withLock { _probes } }
        var authenticated: [String] { lock.withLock { _authenticated } }
        var serverInfoCalls: Int { lock.withLock { _serverInfo } }
        func probe(_ host: String, _ port: Int) { lock.withLock { _probes.append("\(host)|\(port)") } }
        func authenticate(_ address: HostAddress) { lock.withLock { _authenticated.append(address.description) } }
        func serverInfo() { lock.withLock { _serverInfo += 1 } }
    }

    private static func info(_ id: String = hostID) -> HostInfo {
        HostInfo(id: id, name: "Fixture", appVersion: "7.1", gfeVersion: "3.2", httpsPort: 47984, isPaired: true,
                 currentAppID: 0, codecSupport: 0x100, permissions: nil, rawFields: [:])
    }

    private static func wired(_ address: String, _ name: String = "en6", _ index: UInt32 = 12, ipv6: Bool = false) -> WiredRoute {
        WiredRoute(address: address, interface: BoundInterface(index: index, name: name)!, isIPv6: ipv6)
    }

    private func resolve(_ preference: NetworkPreference, saved: String = "gaming-pc.local:48989",
                         environment: [String: String] = [:], overrides: Bool = true,
                         probe: WiredProbeResult = .noWiredInterface,
                         accept: @escaping @Sendable (HostAddress) -> Bool = { _ in true },
                         recorder: Recorder) async throws -> StreamConnectionRoute {
        let client = HostClient(address: try HostAddress(saved))
        let plan = StreamRoutePlan(preference: preference, environment: environment, allowsTestOverrides: overrides)
        return try await StreamConnectionRoute.resolve(client: client, hostID: Self.hostID, preference: preference, plan: plan,
            probe: { host, port in recorder.probe(host, port); return probe },
            authenticate: { _, address, _ in
                recorder.authenticate(address)
                guard accept(address) else { throw HostError.certificateChanged }
                return (HostClient(address: address), Self.info())
            },
            serverInfo: { _ in recorder.serverInfo(); return Self.info() })
    }

    @Test func automaticUsesTheSavedRouteInSystemOrderWithoutProbing() async throws {
        let recorder = Recorder()
        let route = try await resolve(.automatic, probe: .reachable([Self.wired("192.168.1.20")]), recorder: recorder)
        #expect(route.address.description == "gaming-pc.local:48989")
        #expect(route.boundInterface == nil)
        #expect(route.resolverOrder == .systemOrder)
        #expect(route.preparation == RoutePreparation(preference: .automatic, endpoint: .saved, resolverOrder: .systemOrder))
        #expect(!route.usesOrdinaryRouteDespiteEthernet)
        #expect(recorder.probes.isEmpty && recorder.authenticated.isEmpty)
        #expect(recorder.serverInfoCalls == 1)
    }

    @Test func preferIPv4KeepsTheSavedRouteAndOrdersIPv4FirstWithoutBinding() async throws {
        let recorder = Recorder()
        let route = try await resolve(.preferIPv4, recorder: recorder)
        #expect(route.address.description == "gaming-pc.local:48989")
        #expect(route.resolverOrder == .ipv4First)
        #expect(route.boundInterface == nil)
        #expect(recorder.probes.isEmpty)
    }

    @Test func preferEthernetBindsTheFirstAuthenticatedWiredRouteAndKeepsTheCustomPort() async throws {
        let recorder = Recorder()
        let route = try await resolve(.preferEthernet, probe: .reachable([
            Self.wired("fe80::1%en6", ipv6: true), Self.wired("192.168.1.20")]), recorder: recorder)
        #expect(recorder.probes == ["gaming-pc.local|48989"], "the saved name and HTTP port are probed")
        #expect(route.address.host == "fe80::1%en6", "scope preserved")
        #expect(route.address.httpPort == 48989, "custom HTTP port preserved")
        #expect(route.boundInterface == BoundInterface(index: 12, name: "en6"))
        #expect(route.resolverOrder == .systemOrder)
        #expect(route.preparation.endpoint == .boundWired)
        #expect(route.preparation.wiredOutcome == .bound)
        #expect(route.preparation.wiredRoutesReachable == 2 && route.preparation.wiredRoutesTried == 1)
        #expect(recorder.serverInfoCalls == 0, "the pinned alternate already authenticated this route")
        #expect(!route.usesOrdinaryRouteDespiteEthernet)
    }

    @Test func aWiredRouteThatFailsTrustIsSkippedAndNeverBound() async throws {
        let recorder = Recorder()
        let route = try await resolve(.preferEthernet, probe: .reachable([
            Self.wired("192.168.1.66", "en7", 13), Self.wired("192.168.1.20")]),
            accept: { $0.host != "192.168.1.66" }, recorder: recorder)
        #expect(recorder.authenticated == ["192.168.1.66:48989", "192.168.1.20:48989"])
        #expect(route.address.host == "192.168.1.20")
        #expect(route.boundInterface == BoundInterface(index: 12, name: "en6"))
        #expect(route.preparation.wiredRoutesTried == 2)
    }

    @Test func noEthernetConnectsLikeAutomaticWithoutANotice() async throws {
        let recorder = Recorder()
        let route = try await resolve(.preferEthernet, probe: .noWiredInterface, recorder: recorder)
        #expect(route.address.description == "gaming-pc.local:48989")
        #expect(route.boundInterface == nil)
        #expect(route.preparation.wiredOutcome == .noWiredInterface)
        #expect(!route.usesOrdinaryRouteDespiteEthernet)
        #expect(recorder.authenticated.isEmpty && recorder.serverInfoCalls == 1)
    }

    @Test func unreachableOrUntrustedEthernetFallsBackToTheOrdinaryRouteWithANotice() async throws {
        let unreachable = try await resolve(.preferEthernet, probe: .unreachable, recorder: Recorder())
        #expect(unreachable.preparation.wiredOutcome == .unreachable)
        #expect(unreachable.boundInterface == nil && unreachable.address.description == "gaming-pc.local:48989")
        #expect(unreachable.usesOrdinaryRouteDespiteEthernet)

        let recorder = Recorder()
        let routes = (1...5).map { Self.wired("192.168.1.\($0)") }
        let untrusted = try await resolve(.preferEthernet, probe: .reachable(routes), accept: { _ in false }, recorder: recorder)
        #expect(recorder.authenticated.count == StreamConnectionRoute.wiredAuthenticationLimit, "bounded")
        #expect(untrusted.preparation.wiredOutcome == .notAuthenticated)
        #expect(untrusted.preparation.wiredRoutesReachable == 5 && untrusted.preparation.wiredRoutesTried == 3)
        #expect(untrusted.boundInterface == nil && untrusted.address.description == "gaming-pc.local:48989")
        #expect(untrusted.usesOrdinaryRouteDespiteEthernet)
        #expect(recorder.serverInfoCalls == 1, "the ordinary route is still authenticated")
    }

    /// The fallback is unbound system routing, which may still be Ethernet: the copy says only that
    /// the preferred route was not used, never that another adapter or no Ethernet carries the stream.
    @Test func theFallbackCopyClaimsNoParticularConnection() {
        for text in [StreamConnectionRoute.ethernetFallbackNotice, StreamConnectionRoute.ethernetFallbackStatus] {
            let lowered = text.lowercased()
            #expect(lowered.contains("normal connection"), "\(text)")
            #expect(!lowered.contains("other") && !lowered.contains("without") && !lowered.contains("wi-fi"), "\(text)")
        }
    }

    @Test func theOrdinaryRouteStillRejectsADifferentHost() async throws {
        let client = HostClient(address: try HostAddress("gaming-pc.local"))
        await #expect(throws: HostError.identityChanged) {
            try await StreamConnectionRoute.resolve(client: client, hostID: Self.hostID, preference: .preferEthernet,
                plan: StreamRoutePlan(preference: .preferEthernet, environment: [:], allowsTestOverrides: false),
                probe: { _, _ in .unreachable }, authenticate: { _, _, _ in throw HostError.certificateChanged },
                serverInfo: { _ in Self.info("another-host") })
        }
    }

    @Test func debugTestEndpointTakesPrecedenceOverEveryPreference() async throws {
        for preference in NetworkPreference.allCases {
            let recorder = Recorder()
            let route = try await resolve(preference, environment: ["SWIFTLIGHT_TEST_STREAM_HOST": " 192.168.1.20:48989 "],
                                          probe: .reachable([Self.wired("192.168.1.21")]), recorder: recorder)
            #expect(route.address.description == "192.168.1.20:48989")
            #expect(route.boundInterface == nil)
            #expect(route.preparation.endpoint == .testOverride)
            #expect(recorder.probes.isEmpty)
            #expect(recorder.authenticated == ["192.168.1.20:48989"], "the override is authenticated with the saved pin")
        }
        let recorder = Recorder()
        let release = try await resolve(.preferEthernet, environment: ["SWIFTLIGHT_TEST_STREAM_HOST": "192.168.1.20"],
                                        overrides: false, probe: .reachable([Self.wired("192.168.1.21")]), recorder: recorder)
        #expect(release.preparation.endpoint == .boundWired, "Release ignores the override")
    }

    @Test func cancellationDuringTheProbeOrAuthenticationNeverReturnsARoute() async throws {
        let client = HostClient(address: try HostAddress("gaming-pc.local"))
        let plan = StreamRoutePlan(preference: .preferEthernet, environment: [:], allowsTestOverrides: false)
        let probing = Task {
            try await StreamConnectionRoute.resolve(client: client, hostID: Self.hostID, preference: .preferEthernet, plan: plan,
                probe: { _, _ in try await Task.sleep(for: .seconds(30)); return .unreachable },
                serverInfo: { _ in Self.info() })
        }
        probing.cancel()
        await #expect(throws: CancellationError.self) { try await probing.value }

        // Late completion: authentication finishes after cancellation, and its result is discarded.
        let started = AsyncStream<Void>.makeStream()
        let authenticating = Task {
            try await StreamConnectionRoute.resolve(client: client, hostID: Self.hostID, preference: .preferEthernet, plan: plan,
                probe: { _, _ in .reachable([Self.wired("192.168.1.20")]) },
                authenticate: { _, address, _ in
                    started.continuation.yield()
                    try? await Task.sleep(for: .milliseconds(200)) // ignores cancellation, like a late reply
                    return (HostClient(address: address), Self.info())
                },
                serverInfo: { _ in Self.info() })
        }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        authenticating.cancel()
        await #expect(throws: CancellationError.self) { try await authenticating.value }
    }

    @Test func transportConfigurationCarriesTheRoutesOrderBindingAndPreparation() throws {
        var display = DisplayGeometry.fallback; display.refreshHz = 60
        let prepared = try StreamConnectionPreparation(appID: 1, settings: StreamSettings(), display: display, host: Self.info(),
            device: .init(hevc: true, av1: false, hdr: false))
        let address = try HostAddress(host: "fe80::1%en6", httpPort: 48989)
        let bound = StreamConnectionRoute(client: HostClient(address: address), address: address, info: Self.info(),
            boundInterface: BoundInterface(index: 12, name: "en6"), resolverOrder: .systemOrder,
            preparation: RoutePreparation(preference: .preferEthernet, endpoint: .boundWired, resolverOrder: .systemOrder, wiredOutcome: .bound))
        let config = prepared.transportConfiguration(route: bound, sessionURL: "rtsp://fixture.invalid", displayRefreshHz: 60)
        #expect(config.address == "fe80::1%en6")
        #expect(config.boundInterface == BoundInterface(index: 12, name: "en6"))
        #expect(config.routePolicy == .systemOrder)
        #expect(config.routePreparation?.wiredOutcome == .bound)
    }
}
