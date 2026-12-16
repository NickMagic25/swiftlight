#if os(iOS)
import Foundation
import MoonlightControllerCore
import MoonlightAppleControllers

/// The page's view of the direct Bluetooth link. Updated on the main actor.
@MainActor final class SteamControllerBluetoothModel: ObservableObject {
    static let shared = SteamControllerBluetoothModel()
    /// The app's one Bluetooth owner. Creating it does not create a CoreBluetooth manager.
    nonisolated static let central = SteamControllerBluetoothCentral(store: SteamControllerBluetoothDefaults()) { display, candidates in
        DispatchQueue.main.async {
            MainActor.assumeIsolated { SteamControllerBluetoothModel.shared.update(display, candidates) }
        }
    }

    @Published private(set) var display: SteamControllerBluetoothDisplay
    /// Opaque choices for S3, in discovery order. Never shown: rows are numbered.
    @Published private(set) var candidates: [UUID] = []

    private init() {
        display = SteamControllerBluetoothFlow(authorization: SteamControllerBluetoothCentral.currentAuthorization,
                                               remembered: nil,
                                               userDisconnected: SteamControllerBluetoothDefaults().loadUserDisconnected()).display
    }

    private func update(_ display: SteamControllerBluetoothDisplay, _ candidates: [UUID]) {
        if self.display != display { self.display = display }
        if self.candidates != candidates { self.candidates = candidates }
    }

    func connect() { Self.central.handle(.connectTapped) }
    func cancel() { Self.central.handle(.cancelTapped) }
    func disconnect() { Self.central.handle(.disconnectTapped) }
    func choose(_ id: UUID) { Self.central.handle(.chose(id)) }
    /// Foreground: reconnect a remembered controller quietly when Bluetooth is already allowed.
    /// Background (not transient inactivity such as the pairing alert) releases every attempt.
    func sceneActive(_ active: Bool) { Self.central.handle(active ? .becameActive : .enteredBackground) }
}

/// Swiftlight's remembered-controller policy, in the app's own defaults (unchanged keys).
struct SteamControllerBluetoothDefaults: SteamControllerBluetoothStore {
    private static let rememberedKey = "mobile.steamControllerLink"
    private static let userDisconnectedKey = "mobile.steamControllerUserDisconnected"
    func loadRemembered() -> UUID? { UserDefaults.standard.string(forKey: Self.rememberedKey).flatMap(UUID.init(uuidString:)) }
    func saveRemembered(_ id: UUID) { UserDefaults.standard.set(id.uuidString, forKey: Self.rememberedKey) }
    func loadUserDisconnected() -> Bool { UserDefaults.standard.bool(forKey: Self.userDisconnectedKey) }
    func saveUserDisconnected(_ value: Bool) { UserDefaults.standard.set(value, forKey: Self.userDisconnectedKey) }
}
#endif
