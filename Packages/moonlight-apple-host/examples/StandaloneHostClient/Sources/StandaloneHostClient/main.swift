import Foundation
import MoonlightGameStreamDiscovery
import MoonlightGameStreamHost

// Memory-only storage: a real app chooses its own Keychain service or storage policy.
final class MemoryStorage: HostCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    var count: Int { lock.withLock { items.count } }
    func read(account: String) throws -> Data? { lock.withLock { items[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { items[account] = data } }
    func remove(account: String) throws { lock.withLock { _ = items.removeValue(forKey: account) } }
}

func check(_ condition: Bool, _ message: String) {
    guard condition else { FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1) }
}

let storage = MemoryStorage()
let store = HostIdentityStore(storage: storage)
// Generates a client certificate and key through the package's private OpenSSL bridge.
try await store.prepareIdentity()
check(storage.count == 1, "identity stored once")
try await store.prepareIdentity()
check(storage.count == 1, "identity reused, not regenerated")

// Synthetic documentation addresses only.
let address = try HostAddress("[2001:db8::7]:48089")
check(address.description == "[2001:db8::7]:48089", "bracketed IPv6 with custom port")
let credential = try ApolloPairingCredential(link: "art://192.0.2.7:47989?pin=1234&passphrase=example&name=Example")
check(String(describing: credential) == "Apollo pairing credential (redacted)", "credential stays redacted")
check((try? HostAddress("host/path")) == nil, "paths are rejected")

// Constructing a client performs no network work.
let client = HostClient(address: credential.address, identityStore: store)
check(await client.address.httpPort == 47989, "client keeps its address")

// Discovery is a separate optional product and starts nothing until start().
let discovery = BonjourHostDiscovery()
check(discovery.hosts.isEmpty, "discovery idle until started")

print("StandaloneHostClient: identity, address, credential and client checks passed")
