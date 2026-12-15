import Foundation
import Testing
import SwiftlightCore

/// The host-emulation preference is Swiftlight settings, not controller-package behavior.
struct MacControllerProfileTests {
    @Test func profileMigrationAndPersistence() throws {
        let old = try JSONDecoder().decode(StreamSettings.self, from: Data(#"{"launchInFullScreen":false}"#.utf8))
        #expect(old.macControllerProfile == .automatic)
        #expect(!old.launchInFullScreen)
        for profile in MacControllerProfile.allCases {
            var saved = old
            saved.macControllerProfile = profile
            let decoded = try JSONDecoder().decode(StreamSettings.self, from: JSONEncoder().encode(saved))
            #expect(decoded == saved)
        }
        #expect(MacControllerProfile.automatic.family(for: .unknown) == .unknown)
        #expect(MacControllerProfile.automatic.family(for: .playStation) == .playStation)
    }
}
