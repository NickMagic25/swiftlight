#if os(iOS)
import Combine
import GameController
import SwiftUI
import SwiftlightCore
import UIKit
import MoonlightControllerCore
import MoonlightAppleControllers

/// Settings → Controllers (slice02 proof/mobile-controller-flow.md). The connection row is live;
/// the host preference is staged with the sheet's Save/Cancel.
struct MobileControllerSettingsSection: View {
    @Binding var profile: MacControllerProfile
    @ObservedObject private var bluetooth = SteamControllerBluetoothModel.shared
    @State private var standardRoute = SteamControllerStatus.gameControllerRouteAvailable()

    var body: some View {
        Section {
            NavigationLink {
                SteamControllerPage()
            } label: {
                LabeledContent {
                    Text(SteamControllerStatus(bluetooth.display, standardRoute: standardRoute).rowValue)
                } label: {
                    Label("Steam Controller", systemImage: "gamecontroller")
                }
            }
            .accessibilityIdentifier("steamControllerRow")
            Picker("Preferred host controller", selection: $profile) {
                ForEach(MacControllerProfile.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("preferredHostController")
        } header: {
            Text("Controllers")
        } footer: {
            Text(SteamControllerStatus.sectionFooter)
        }
        .onReceive(SteamControllerStatus.gameControllerChanges) { _ in
            standardRoute = SteamControllerStatus.gameControllerRouteAvailable()
        }
    }
}

struct SteamControllerPage: View {
    @Environment(\.openURL) private var openURL
    @ObservedObject private var bluetooth = SteamControllerBluetoothModel.shared
    @State private var standardRoute = SteamControllerStatus.gameControllerRouteAvailable()

    private var status: SteamControllerStatus { SteamControllerStatus(bluetooth.display, standardRoute: standardRoute) }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Steam Controller")
                            Text(status.statusLine)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } icon: {
                        Image(systemName: "gamecontroller")
                    }
                    Spacer(minLength: 0)
                    if status.inProgress { ProgressView() }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Steam Controller")
                .accessibilityValue(status.statusLine)
                .accessibilityAddTraits(status.inProgress ? .updatesFrequently : [])
                .accessibilityIdentifier("steamControllerStatus")
            }
            if case .choosing = bluetooth.display {
                Section {
                    ForEach(Array(bluetooth.candidates.enumerated()), id: \.element) { offset, id in
                        HStack {
                            Text(offset == 0 ? "Steam Controller" : "Steam Controller \(offset + 1)")
                            Spacer()
                            Button("Connect") { bluetooth.choose(id) }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            Section {
                ForEach(status.actions, id: \.self) { action in
                    Button(action.title) { perform(action) }
                        .accessibilityIdentifier("steamController\(action.rawValue)")
                }
            } footer: {
                Text(status.footer + (status.footer.isEmpty ? "" : " ") + String(localized: "Changes here take effect right away."))
            }
        }
        .navigationTitle("Steam Controller")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(SteamControllerStatus.gameControllerChanges) { _ in
            standardRoute = SteamControllerStatus.gameControllerRouteAvailable()
        }
        .onChange(of: bluetooth.display) { old, new in
            if let announcement = SteamControllerStatus.announcement(from: old, to: new) {
                AccessibilityNotification.Announcement(announcement).post()
            }
        }
    }

    private func perform(_ action: SteamControllerStatus.Action) {
        switch action {
        case .connect, .tryAgain: bluetooth.connect()
        case .cancel: bluetooth.cancel()
        case .disconnect: bluetooth.disconnect()
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }
}

/// Copy and actions for each design state. User copy carries no backend or report terms.
@MainActor struct SteamControllerStatus {
    enum Action: String, Hashable {
        case connect, tryAgain, cancel, disconnect, openSettings
        var title: LocalizedStringKey {
            switch self {
            case .connect: "Connect Controller"
            case .tryAgain: "Try Again"
            case .cancel: "Cancel"
            case .disconnect: "Disconnect"
            case .openSettings: "Open Settings"
            }
        }
    }

    let rowValue: String
    let statusLine: String
    let actions: [Action]
    let footer: String
    let inProgress: Bool

    static var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    static var sectionFooter: String {
        String(localized: "Steam Controller connects your controller to this \(device) over Bluetooth. Preferred host controller chooses the controller type your computer creates. Auto Detect matches the connected controller.")
    }

    init(_ display: SteamControllerBluetoothDisplay, standardRoute: Bool) {
        let notConnected = String(localized: "Not Connected"), connecting = String(localized: "Connecting…")
        if standardRoute, [.permissionNotAsked, .notConnected, .disconnectedByUser].contains(display) {
            // S14: no direct link, but GameController delivers the controller's standard controls.
            self.init(row: String(localized: "Connected"), status: String(localized: "Connected as a standard controller"),
                      actions: [.connect],
                      footer: String(localized: "Buttons and sticks work. Connect here to use Steam Controller features with compatible computers."))
            return
        }
        switch display {
        case .permissionNotAsked:
            self.init(row: notConnected, status: notConnected, actions: [.connect],
                      footer: String(localized: "Turn on your Steam Controller and keep it near this \(Self.device). Swiftlight will ask to use Bluetooth."))
        case .notConnected:
            self.init(row: notConnected, status: notConnected, actions: [.connect],
                      footer: String(localized: "Turn on your Steam Controller and keep it near this \(Self.device)."))
        case .looking:
            self.init(row: connecting, status: String(localized: "Looking for your controller…"), actions: [.cancel],
                      footer: String(localized: "Keep the controller on and nearby."), inProgress: true)
        case .choosing:
            self.init(row: connecting, status: String(localized: "Choose a controller"), actions: [.cancel],
                      footer: String(localized: "Choose the controller you want to connect."))
        case .connecting:
            self.init(row: connecting, status: connecting, actions: [.cancel],
                      footer: String(localized: "If iOS asks to pair, tap Pair."), inProgress: true)
        case .connected(let stopped):
            self.init(row: String(localized: "Connected"), status: String(localized: "Connected"), actions: [.disconnect],
                      footer: stopped
                        ? String(localized: "Vibration stopped working on this connection. Disconnect and connect again to restore it.")
                        : String(localized: "Swiftlight reconnects to this controller automatically. To forget it, use Bluetooth in the Settings app."))
        case .reconnecting:
            self.init(row: connecting, status: String(localized: "Reconnecting…"), actions: [.cancel], footer: "", inProgress: true)
        case .notFound:
            self.init(row: notConnected, status: String(localized: "Not found"), actions: [.tryAgain],
                      footer: String(localized: "Make sure the controller is on, charged and nearby. If it's connected to another device, disconnect it there first."))
        case .couldNotConnect:
            self.init(row: notConnected, status: String(localized: "Couldn't connect"), actions: [.tryAgain],
                      footer: String(localized: "If iOS asked to pair, tap Pair. You can also remove the controller in Bluetooth settings and try again."))
        case .disconnectedByUser:
            self.init(row: notConnected, status: notConnected, actions: [.connect],
                      footer: String(localized: "Swiftlight won't reconnect until you connect again."))
        case .bluetoothOff:
            self.init(row: String(localized: "Bluetooth Off"), status: String(localized: "Bluetooth Off"), actions: [],
                      footer: String(localized: "Turn on Bluetooth in Control Center or Settings."))
        case .denied:
            self.init(row: String(localized: "No Access"), status: String(localized: "No Access"), actions: [.openSettings],
                      footer: String(localized: "Allow Bluetooth for Swiftlight in Settings to connect your controller."))
        case .restricted:
            self.init(row: String(localized: "Not Available"), status: String(localized: "Not Available"), actions: [],
                      footer: String(localized: "Bluetooth access is restricted on this device."))
        case .unsupported:
            self.init(row: String(localized: "Not Available"), status: String(localized: "Not Available"), actions: [],
                      footer: String(localized: "This device can't connect to a Steam Controller."))
        }
    }

    private init(row: String, status: String, actions: [Action], footer: String, inProgress: Bool = false) {
        rowValue = row; statusLine = status; self.actions = actions; self.footer = footer; self.inProgress = inProgress
    }

    /// VoiceOver announces outcomes only, not intermediate steps.
    static func announcement(from old: SteamControllerBluetoothDisplay, to new: SteamControllerBluetoothDisplay) -> String? {
        switch new {
        case .connected where !(old == .connected(vibrationStopped: false) || old == .connected(vibrationStopped: true)):
            String(localized: "Steam Controller connected")
        case .notFound where old != .notFound: String(localized: "Steam Controller not found")
        case .couldNotConnect where old != .couldNotConnect: String(localized: "Couldn't connect Steam Controller")
        case .reconnecting where old == .connected(vibrationStopped: false) || old == .connected(vibrationStopped: true):
            String(localized: "Steam Controller connection lost")
        default: nil
        }
    }

    /// An actual GameController input route for the Steam Controller, not mere device presence.
    @MainActor static func gameControllerRouteAvailable() -> Bool {
        GCController.controllers().contains { GameControllerDevices.isSteamController($0) && $0.extendedGamepad != nil }
    }

    static var gameControllerChanges: AnyPublisher<Void, Never> {
        Publishers.Merge(NotificationCenter.default.publisher(for: .GCControllerDidConnect),
                         NotificationCenter.default.publisher(for: .GCControllerDidDisconnect))
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }
}
#endif
