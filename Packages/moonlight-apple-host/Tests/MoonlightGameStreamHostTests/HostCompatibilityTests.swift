import Foundation
import Security
import Testing
@testable import MoonlightGameStreamHost

// Existing Swiftlight installations read their client identity and pins through these
// exact values. A change here is a credential migration, never a cleanup.
@Test func compatibilityConstantsAreUnchanged() {
    #expect(HostCompatibility.identityKeychainService == "net.swiftlight.client.identity")
    #expect(HostCompatibility.identityAccount == "identity-v1")
    #expect(HostCompatibility.pinAccountPrefix == "host-pin:")
    #expect(HostCompatibility.defaultClientName == "Swiftlight")
    #expect(HostCompatibility.userAgent == "Swiftlight/1")
    #expect(HostCompatibility.savedHostsDirectoryName == "Swiftlight")
    #expect(HostCompatibility.savedHostsFileName == "hosts.json")
    #expect(HostCompatibility.certificateCommonName == "Swiftlight GameStream Client")
    #expect(HostCompatibility.pkcs12FriendlyName == "Swiftlight")
}

@Test func defaultStoresKeepSwiftlightLocations() throws {
    // Inspect configuration only; no Keychain item is read or written.
    let shared = try #require(HostIdentityStore.shared.keychain as? KeychainHostCredentialStorage)
    #expect(shared.configuration.service == "net.swiftlight.client.identity")
    #expect(shared.configuration.backend == .applicationDefault)
    let custom = try #require(HostIdentityStore(service: "example.client").keychain as? KeychainHostCredentialStorage)
    #expect(custom.configuration.service == "example.client")
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    #expect(SavedHostStore.defaultURL == support.appendingPathComponent("Swiftlight", isDirectory: true)
        .appendingPathComponent("hosts.json"))
}

@Test func envelopeEncodingAndCertificateSubjectAreStable() throws {
    let identity = try HostIdentityEnvelope.generate()
    let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(identity)) as? [String: Any])
    #expect(Set(object.keys) == ["uniqueID", "certificate", "privateKey", "pkcs12", "password"])
    #expect(identity.uniqueID.count == 16)
    let der = try PairingCrypto.der(identity.certificate)
    let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
    #expect(SecCertificateCopySubjectSummary(certificate) as String? == HostCompatibility.certificateCommonName)
    // The PKCS#12 friendly name is written by the C bridge's own literal. The certificate
    // bag is unencrypted, so its friendlyName attribute (OID 1.2.840.113549.1.9.20, a
    // BMPString) is readable in the DER. Security's memory-only import reports no label.
    let friendlyNameOID: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x14]
    let name = Array(HostCompatibility.pkcs12FriendlyName.utf16).flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    let bmp: [UInt8] = [0x1E, UInt8(name.count)] + name
    let bytes = [UInt8](identity.pkcs12)
    let attributes = bytes.indices.filter { bytes[$0...].starts(with: friendlyNameOID) }
    #expect(!attributes.isEmpty)
    for start in attributes {
        let window = bytes[start..<min(bytes.count, start + friendlyNameOID.count + 4 + bmp.count)]
        #expect(window.indices.contains { bytes[$0...].starts(with: bmp) }, "friendlyName is not \(HostCompatibility.pkcs12FriendlyName)")
    }
    #expect(try identity.tlsIdentity() as SecIdentity? != nil)
}

/// Bytes in the stored format written before the extraction (`identity-v1`): JSON with
/// `Data` fields as base64 strings. Placeholder values only; this is not key material.
let legacyEnvelopeFixture = Data(#"""
{"uniqueID":"0123456789abcdef","certificate":"LS0tLS1DRVJULUZJWFRVUkUtLS0tLQo=","privateKey":"LS0tLS1LRVktRklYVFVSRS0tLS0tCg==","pkcs12":"AAECAwQFBgc=","password":"fixture-password"}
"""#.utf8)

@Test func legacyStoredEnvelopeIsDecodedAndReusedWithoutRewrite() async throws {
    let decoded = try JSONDecoder().decode(HostIdentityEnvelope.self, from: legacyEnvelopeFixture)
    #expect(decoded.uniqueID == "0123456789abcdef")
    #expect(decoded.certificate == Data("-----CERT-FIXTURE-----\n".utf8))
    #expect(decoded.privateKey == Data("-----KEY-FIXTURE-----\n".utf8))
    #expect(decoded.pkcs12 == Data([0, 1, 2, 3, 4, 5, 6, 7]))
    #expect(decoded.password == "fixture-password")
    // Today's encoder writes the same keys and the same base64 representation.
    let reencoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: String])
    let legacy = try #require(try JSONSerialization.jsonObject(with: legacyEnvelopeFixture) as? [String: String])
    #expect(reencoded == legacy)
    // A store over existing storage returns that identity and never regenerates or rewrites it.
    let storage = RecordingStorage()
    try storage.write(legacyEnvelopeFixture, account: "identity-v1")
    let writesBefore = storage.writeCount
    let store = HostIdentityStore(storage: storage)
    try await store.prepareIdentity()
    #expect(try await store.identity().uniqueID == "0123456789abcdef")
    #expect(storage.writeCount == writesBefore)
    #expect(try storage.read(account: "identity-v1") == legacyEnvelopeFixture)
}

@Test func publicStorageSeamPersistsIdentityAndPinsUnderCompatibleAccounts() async throws {
    let storage = RecordingStorage()
    let store = HostIdentityStore(storage: storage)
    let first = try await store.identity()
    #expect(storage.accounts == ["identity-v1"])
    try await store.savePin(Data([7]), keys: ["host.example:47989", "HOST-ID"])
    #expect(storage.accounts == ["HOST-ID", "host.example:47989", "identity-v1"].map {
        $0 == "identity-v1" ? $0 : "host-pin:" + $0 }.sorted())
    // A fresh store over the same storage reuses the identity instead of regenerating it.
    let reopened = HostIdentityStore(storage: storage)
    #expect(try await reopened.identity().uniqueID == first.uniqueID)
    #expect(try await reopened.pin("HOST-ID") == Data([7]))
    try await reopened.removePins(["HOST-ID"])
    #expect(try await HostIdentityStore(storage: storage).pin("HOST-ID") == nil)
    #expect(storage.accounts.contains("identity-v1"))
}

private final class RecordingStorage: HostCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var writes = 0
    var accounts: [String] { lock.withLock { items.keys.sorted() } }
    var writeCount: Int { lock.withLock { writes } }
    func read(account: String) throws -> Data? { lock.withLock { items[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { items[account] = data; writes += 1 } }
    func remove(account: String) throws { lock.withLock { _ = items.removeValue(forKey: account) } }
}
