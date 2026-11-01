import Foundation
import Network
import Testing
@testable import SwiftlightHost

struct HostRouteTests {
    @Test func onlyAnAvailableEthernetRouteFallingBackToWiFiNeedsANotice() {
        #expect(HostRoutePolicy.needsWiFiFallbackNotice(ethernetAvailable: true, usingWiFi: true))
        #expect(!HostRoutePolicy.needsWiFiFallbackNotice(ethernetAvailable: false, usingWiFi: true))
        #expect(!HostRoutePolicy.needsWiFiFallbackNotice(ethernetAvailable: true, usingWiFi: false))
        #expect(!HostRoutePolicy.needsWiFiFallbackNotice(ethernetAvailable: false, usingWiFi: false))
    }

    @Test func ethernetPrecedesWiFiAndDuplicateInterfacesAreRemoved() {
        #expect(HostRoutePolicy.ordered([
            .init(kind: .wifi, index: 11), .init(kind: .ethernet, index: 22),
            .init(kind: .ethernet, index: 22), .init(kind: .wifi, index: 0)
        ]) == [.init(kind: .ethernet, index: 22), .init(kind: .wifi, index: 11), .init(kind: .system, index: 0)])
    }

    @Test func reachableEthernetStopsBeforeWiFi() async throws {
        let attempts = RouteAttempts()
        let result = try await HostRoutePolicy.select(candidates) { candidate in
            await attempts.add(candidate.kind)
            return candidate.index
        }
        #expect(result == 22)
        #expect(await attempts.kinds == [.ethernet])
    }

    @Test func unreachableEthernetFallsBackToWiFiBeforeSystemRoute() async throws {
        let attempts = RouteAttempts()
        let result = try await HostRoutePolicy.select(candidates) { candidate in
            await attempts.add(candidate.kind)
            if candidate.kind == .ethernet { throw HostError.timeout }
            return candidate.index
        }
        #expect(result == 11)
        #expect(await attempts.kinds == [.ethernet, .wifi])
    }

    @Test func otherRoutesRemainAvailableWhenPhysicalRoutesCannotReachHost() async throws {
        let attempts = RouteAttempts()
        let result = try await HostRoutePolicy.select(candidates) { candidate in
            await attempts.add(candidate.kind)
            if candidate.index != 0 { throw HostError.networkFailure(-1004) }
            return candidate.index
        }
        #expect(result == 0)
        #expect(await attempts.kinds == [.ethernet, .wifi, .system])
    }

    @Test func trustIdentityPermissionsAndKeychainFailuresNeverTriggerFallback() async throws {
        for error in [HostError.certificateChanged, .identityChanged, .notPaired, .permissionDenied, .keychain(-1)] {
            let attempts = RouteAttempts()
            await #expect(throws: error) {
                try await HostRoutePolicy.select(candidates) { candidate -> UInt32 in
                    await attempts.add(candidate.kind)
                    throw error
                }
            }
            #expect(await attempts.kinds == [.ethernet])
        }
    }

    @Test func cancellationDoesNotAttemptAnotherInterface() async throws {
        let attempts = RouteAttempts()
        await #expect(throws: CancellationError.self) {
            try await HostRoutePolicy.select(candidates) { candidate -> UInt32 in
                await attempts.add(candidate.kind)
                throw CancellationError()
            }
        }
        #expect(await attempts.kinds == [.ethernet])
        let task = Task {
            try await HostRoutePolicy.select(candidates) { _ -> UInt32 in
                withUnsafeCurrentTask { $0?.cancel() }
                return 22
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func allUnreachableCandidatesReturnNetworkFailure() async throws {
        await #expect(throws: HostError.connectionFailed) {
            try await HostRoutePolicy.select(candidates) { _ -> UInt32 in throw HostError.connectionFailed }
        }
    }

    private var candidates: [HostRouteCandidate] {
        [.init(kind: .ethernet, index: 22), .init(kind: .wifi, index: 11), .init(kind: .system, index: 0)]
    }
}

private actor RouteAttempts {
    private(set) var kinds: [HostRouteCandidate.Kind] = []
    func add(_ kind: HostRouteCandidate.Kind) { kinds.append(kind) }
}
