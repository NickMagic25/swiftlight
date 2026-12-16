import Foundation
import Security
import Testing
@testable import MoonlightGameStreamHost

enum ResponseFamily: String, CaseIterable, Sendable { case sunshine, vibepollo, rubylight }

struct ResponseProfile: Decodable, Sendable {
    struct Failure: Decodable, Sendable { let resource: String; let operation: String; let status: Int }
    let family: String
    let hostID: String
    let publicCurrentApp: Int
    let codecSupport: UInt32
    let permissions: UInt32?
    let pyrowaveHostLinkMbps: Int?
    let extendedApps: Bool
    let sessionURL: String
    let failures: [Failure]

    static func load(_ family: ResponseFamily) throws -> Self {
        let url = try #require(Bundle.module.url(forResource: "profiles", withExtension: "json",
                                                subdirectory: "Fixtures/HostResponses"))
        let profiles = try JSONDecoder().decode([Self].self, from: Data(contentsOf: url))
        return try #require(profiles.first { $0.family == family.rawValue })
    }
    func data(_ name: String, httpsPort: UInt16? = nil) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "xml",
                                                subdirectory: "Fixtures/HostResponses/\(family)"))
        let text = try String(contentsOf: url, encoding: .utf8)
        // Only the actual listener's ephemeral port is substituted for loopback TLS.
        return Data((httpsPort.map { text.replacingOccurrences(of: "<HttpsPort>48184</HttpsPort>",
                                      with: "<HttpsPort>\($0)</HttpsPort>") } ?? text).utf8)
    }
    func peer(_ replies: [String: [Data]]) throws -> FixtureServer {
        try FixtureServer(reportsPaired: true, scriptedReplies: replies)
    }
    func client(server: FixtureServer, vault: TestIdentityVault, host: String = "fe80::1%fixture0") async throws -> HostClient {
        let address = try HostAddress(host: host, httpPort: 48089)
        try await vault.savePin(server.certificateDER, keys: [hostID, address.description])
        return HostClient(address: address, hostID: hostID, identityStore: vault, transport: server)
    }
}

@Suite struct HostResponseFixtureTests {
    @Test(arguments: ResponseFamily.allCases)
    func resourcesExerciseTheRealXMLParser(_ family: ResponseFamily) throws {
        let profile = try ResponseProfile.load(family)
        let publicInfo = try HostXML(data: profile.data("serverinfo-http")).serverInfo(defaultHTTPSPort: 47984, authenticated: false)
        #expect(publicInfo.id == profile.hostID && publicInfo.appVersion == "7.1.431.-1")
        #expect(!publicInfo.isPaired && publicInfo.currentAppID == profile.publicCurrentApp)
        #expect(publicInfo.pyrowaveHostLinkMbps == nil)
        let busy = try HostXML(data: profile.data("serverinfo-busy")).serverInfo(defaultHTTPSPort: 47984, authenticated: true)
        #expect(busy.isPaired && busy.currentAppID == 101 && busy.httpsPort == 48184)
        #expect(busy.codecSupport == profile.codecSupport && busy.permissions == profile.permissions)
        #expect(busy.pyrowaveHostLinkMbps == profile.pyrowaveHostLinkMbps)
        #expect(try HostXML(data: profile.data("serverinfo-free")).serverInfo(defaultHTTPSPort: 47984, authenticated: true).currentAppID == 0)
        if family == .rubylight {
            #expect(busy.rawFields["RustHostVersion"] == "7.9.4")
            #expect(busy.rawFields["HostPlatform"] == "windows")
            #expect(busy.rawFields["RustHostLastFailure"] == "")
        }
        if family == .vibepollo { #expect(busy.rawFields["HostPlatform"] == nil) }
        let apps = try HostXML(data: profile.data("applist")).apps()
        #expect(apps.map(\.id) == [101, 202])
        #expect(apps.map(\.name) == ["Synthetic Desktop", "Synthetic & HDR <Demo>"])
        #expect(apps.map(\.supportsHDR) == [false, true])
        #expect(apps.allSatisfy { ($0.uuid != nil) == profile.extendedApps })
        #expect(try HostXML(data: profile.data("launch")).fields["gamesession"] == "1")
        #expect(try HostXML(data: profile.data("resume")).fields["resume"] == "1")
        let emptyList = try #require(Bundle.module.url(forResource: "empty-applist", withExtension: "xml",
                                                       subdirectory: "Fixtures/HostResponses"))
        #expect(try HostXML(data: Data(contentsOf: emptyList)).apps().isEmpty)
    }

    @Test(arguments: ResponseFamily.allCases)
    func resourceRepliesDriveHostClientActionsAndScopedCustomPorts(_ family: ResponseFamily) async throws {
        let p = try ResponseProfile.load(family), vault = try TestIdentityVault()
        let free = try p.data("serverinfo-free"), busy = try p.data("serverinfo-busy")
        let server = try p.peer([
            "http:serverinfo": [p.data("serverinfo-http")],
            "https:serverinfo": [free, free, busy, busy, busy, free],
            "https:applist": [p.data("applist")], "https:launch": [p.data("launch")],
            "https:resume": [p.data("resume")], "https:cancel": [p.data("cancel")]
        ])
        let client = try await p.client(server: server, vault: vault)
        #expect(try await client.apps().count == 2)
        let request = try StreamLaunchRequest(appID: 101, width: 1920, height: 1080, fps: 60,
                                              inputKey: Data(repeating: 0x42, count: 16), inputKeyID: 0x80000001)
        #expect(try await client.launchOrResume(request).sessionURL == p.sessionURL)
        #expect(try await client.launchOrResume(request).sessionURL == p.sessionURL)
        await #expect(throws: RunningApplicationConflict.self) { try await client.prepareApplication(202) }
        #expect(await server.operations.contains("https:cancel") == false)
        try await client.quitApplication(expectedAppID: 101)
        #expect(await server.operations == ["http:serverinfo", "https:serverinfo", "https:applist",
            "https:serverinfo", "https:launch", "https:serverinfo", "https:resume", "https:serverinfo",
            "https:serverinfo", "https:cancel", "https:serverinfo"])
        #expect(await server.remainingScriptedReplies == 0)
        let requests = await server.requests
        for recorded in requests {
            #expect(normalizedTLSHost(recorded.url.host ?? "") == "fe80::1%fixture0")
            #expect(recorded.url.port == (recorded.url.scheme == "https" ? 48184 : 48089))
        }
        for recorded in requests.filter({ ["/launch", "/resume"].contains($0.url.path) }) {
            let query = try #require(URLComponents(url: recorded.url, resolvingAgainstBaseURL: false)?.queryItems)
            let values = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
            #expect(values["appid"] == "101" && values["mode"] == "1920x1080x60")
            #expect(values["rikeyid"] == "-2147483647")
            #expect(recorded.url.scheme == "https")
        }
        #expect(try await vault.pin(p.hostID) == server.certificateDER)
    }

    @Test(arguments: ResponseFamily.allCases)
    func hostFailuresAreParsedWithoutRetryingPlainHTTP(_ family: ResponseFamily) async throws {
        let p = try ResponseProfile.load(family), vault = try TestIdentityVault()
        var replies: [String: [Data]] = [
            "http:serverinfo": [try p.data("serverinfo-http")],
            "https:serverinfo": Array(repeating: try p.data("serverinfo-free"), count: p.failures.count)
        ]
        for failure in p.failures { replies["https:" + failure.operation, default: []].append(try p.data(failure.resource)) }
        let server = try p.peer(replies), client = try await p.client(server: server, vault: vault)
        let request = try StreamLaunchRequest(appID: 101, width: 1280, height: 720, fps: 60,
                                              inputKey: Data(repeating: 0x17, count: 16), inputKeyID: 1)
        for failure in p.failures {
            let expected = [401, 403].contains(failure.status) ? HostError.permissionDenied : .hostStatus(failure.status)
            await #expect(throws: expected) {
                if failure.operation == "resume" { _ = try await client.resume(request) }
                else { _ = try await client.launch(request) }
            }
        }
        #expect(await server.operations.filter { $0.hasPrefix("http:") } == ["http:serverinfo"])
        #expect(await server.remainingScriptedReplies == 0)
    }

    @Test(arguments: [ResponseFamily.vibepollo, .rubylight])
    func permissionTilesAndQuitRefusalsRemainFailures(_ family: ResponseFamily) async throws {
        let p = try ResponseProfile.load(family), vault = try TestIdentityVault()
        let refusals = family == .rubylight ? ["cancel-forbidden", "cancel-auth"] : ["cancel-forbidden"]
        let server = try p.peer([
            "http:serverinfo": [p.data("serverinfo-http")],
            "https:serverinfo": [p.data("serverinfo-free")] + Array(repeating: p.data("serverinfo-busy"), count: refusals.count),
            "https:applist": [p.data("applist-permission")], "https:cancel": refusals.map { try p.data($0) }
        ])
        let client = try await p.client(server: server, vault: vault)
        await #expect(throws: HostError.permissionDenied) { try await client.apps() }
        for _ in refusals {
            await #expect(throws: HostError.permissionDenied) { try await client.quitApplication(expectedAppID: 101) }
        }
        #expect(await server.operations.last == "https:cancel")
        #expect(await server.remainingScriptedReplies == 0)
    }

    @Test(arguments: ResponseFamily.allCases)
    func untrustedClaimsChangedPinsAndIdentitiesNeverBecomeTrusted(_ family: ResponseFamily) async throws {
        let p = try ResponseProfile.load(family)
        let claimed = try p.data("serverinfo-busy")
        let publicPeer = try p.peer(["http:serverinfo": [claimed, claimed]])
        let emptyVault = try TestIdentityVault()
        let publicClient = try HostClient(address: HostAddress("fixture.invalid:48089"), hostID: p.hostID,
                                          identityStore: emptyVault, transport: publicPeer)
        #expect(try await publicClient.serverInfo().isPaired == false)
        #expect(await publicPeer.operations == ["http:serverinfo", "http:serverinfo"])
        #expect(try await emptyVault.pin(p.hostID) == nil)

        let wrongPinVault = try TestIdentityVault(), wrongPinPeer = try p.peer(["http:serverinfo": [p.data("serverinfo-http")]])
        try await wrongPinVault.savePin(Data([0x51, 0x52]), keys: [p.hostID])
        let wrongPinClient = try HostClient(address: HostAddress("fixture.invalid:48089"), hostID: p.hostID,
                                            identityStore: wrongPinVault, transport: wrongPinPeer)
        await #expect(throws: HostError.certificateChanged) { try await wrongPinClient.serverInfo() }
        #expect(await wrongPinPeer.operations == ["http:serverinfo", "https:serverinfo"])

        let changed = Data(String(decoding: claimed, as: UTF8.self).replacingOccurrences(of: p.hostID,
            with: "f0000000-0000-4000-8000-999999999999").utf8)
        let vault = try TestIdentityVault(), server = try p.peer([
            "http:serverinfo": [p.data("serverinfo-http")], "https:serverinfo": [changed]
        ])
        let client = try await p.client(server: server, vault: vault)
        await #expect(throws: HostError.identityChanged) { try await client.serverInfo() }
        #expect(try await vault.pin(p.hostID) == server.certificateDER)
    }

    @Test(arguments: ResponseFamily.allCases)
    func malformedRepliesAndLegacyGenerationStayRejected(_ family: ResponseFamily) async throws {
        let p = try ResponseProfile.load(family), original = try p.data("serverinfo-free")
        let text = String(decoding: original, as: UTF8.self)
        #expect(throws: HostError.invalidResponse) { try HostXML(data: Data(original.prefix(original.count / 2))) }
        let invalidPort = Data(text.replacingOccurrences(of: "<HttpsPort>48184</HttpsPort>", with: "<HttpsPort>65536</HttpsPort>").utf8)
        #expect(throws: HostError.invalidResponse) { try HostXML(data: invalidPort).serverInfo(defaultHTTPSPort: 47984, authenticated: true) }
        let legacy = Data(text.replacingOccurrences(of: "7.1.431.-1", with: "6.0.0.0").utf8)
        let peer = try p.peer(["http:serverinfo": [legacy, legacy]]), vault = try TestIdentityVault()
        let client = try HostClient(address: HostAddress("fixture.invalid"), hostID: p.hostID,
                                    identityStore: vault, transport: peer)
        await #expect(throws: HostError.unsupportedHost) { try await client.pair(pin: "1234") }
        #expect(await peer.operations == ["http:serverinfo", "http:serverinfo"])
        #expect(try await vault.pin(p.hostID) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15),
          arguments: ResponseFamily.allCases)
    func fixtureXMLTraversesHostClientAndRealLoopbackMutualTLS(_ family: ResponseFamily) async throws {
        guard #available(macOS 15, iOS 18, tvOS 18, *) else { return }
        let p = try ResponseProfile.load(family), vault = try TestIdentityVault()
        let server = try FixtureServer(scriptedReplies: [:], networkHTTPS: true)
        let listener = try LocalMutualTLSPeer(identity: server.envelope, expectedClient: PairingCrypto.der(vault.envelope.certificate))
        let port = try await listener.start()
        defer { listener.stop() }
        let discovery = try p.data("serverinfo-http", httpsPort: port)
        await server.setScriptedReplies(["http:serverinfo": [discovery]])
        listener.setResponse(try p.data("serverinfo-free", httpsPort: port))
        let client = try await p.client(server: server, vault: vault, host: "127.0.0.1")
        let info = try await client.serverInfo()
        #expect(info.id == p.hostID && info.isPaired && info.httpsPort == Int(port))
        #expect(await server.operations == ["http:serverinfo", "https:serverinfo"])
        listener.setResponse(try p.data("resume-unavailable"))
        await #expect(throws: HostError.hostStatus(503)) { try await client.serverInfo() }
        // Hosts encode these protocol refusals inside HTTP200 XML. HTTP403 over
        // the synthetic client-certificate peer is a different transport case.
        let refusal = family == .sunshine ? "launch-encryption-required"
            : (family == .vibepollo ? "launch-forbidden" : "launch-auth")
        listener.setResponse(try p.data(refusal))
        await #expect(throws: HostError.permissionDenied) { try await client.serverInfo() }
        listener.setResponse(try p.data("serverinfo-free", httpsPort: port))
        #expect(try await client.serverInfo().isPaired)
        #expect(await server.operations.filter { $0.hasPrefix("http:") } == ["http:serverinfo"])
    }
}
