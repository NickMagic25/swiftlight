import Foundation

/// Persisted and wire identifiers inherited from Swiftlight, the package's first client.
///
/// Existing installations depend on these exact values. Changing the Keychain service,
/// an account name or the envelope encoding can orphan the saved client identity and
/// certificate pins and force every user to pair again. They are therefore the package
/// defaults, so `HostIdentityStore.shared`, `HostClient` and `SavedHostStore()` behave
/// byte-for-byte as before the extraction.
///
/// A new app should choose its own storage namespace deliberately: pass its own service
/// (or `HostCredentialStorage`) to `HostIdentityStore` and its own URL to
/// `SavedHostStore`. The certificate subject and PKCS#12 name are fixed in the private
/// crypto bridge for every generated identity and are listed here for reference only.
public enum HostCompatibility {
    /// Default Keychain service for the client identity and host pins.
    public static let identityKeychainService = "net.swiftlight.client.identity"
    /// Account holding the JSON client identity envelope.
    public static let identityAccount = "identity-v1"
    /// Prefix of each host certificate pin account; the suffix is a host address or ID.
    public static let pinAccountPrefix = "host-pin:"
    /// Default `devicename` sent while pairing.
    public static let defaultClientName = "Swiftlight"
    /// User-Agent of every host HTTP request.
    public static let userAgent = "Swiftlight/1"
    /// Default saved-host location: Application Support/<directory>/<file>.
    public static let savedHostsDirectoryName = "Swiftlight"
    public static let savedHostsFileName = "hosts.json"
    /// Subject common name of generated client certificates (fixed in CHostCrypto).
    public static let certificateCommonName = "Swiftlight GameStream Client"
    /// Friendly name inside the in-memory PKCS#12 transport envelope (fixed in CHostCrypto).
    public static let pkcs12FriendlyName = "Swiftlight"
}
