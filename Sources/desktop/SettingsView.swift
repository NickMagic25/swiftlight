#if os(macOS)
import SwiftUI
import GameController
import SwiftlightCore
import MoonlightAppleControllers

struct SettingsView: View {
    @ObservedObject var model: ClientModel
    @ObservedObject private var controllers = ControllerHub.shared
    @State private var valveHardwarePresent = false
    @State private var inputMonitoringGranted = false
    @State private var showHomeButtonInstructions = false
    @Environment(\.openURL) private var openURL
    var body: some View {
        Form {
            StreamSettingsSections(settings: $model.settings, preferences: $model.statisticsPreferences,
                                   display: model.display, hardwareDetail: model.hardwareDetail)
                .onChange(of: model.statisticsPreferences) { _, _ in model.saveStatisticsPreferences() }
            Section("Controllers") {
                Picker("Preferred host controller", selection: $model.settings.macControllerProfile) {
                    ForEach(MacControllerProfile.allCases, id: \.self) { profile in
                        Text(profile.label).tag(profile)
                    }
                }.pickerStyle(.menu)
                Text("Auto Detect uses the connected controller’s family. The host chooses the virtual controller according to its configuration and installed drivers.")
                    .font(.caption).foregroundStyle(.secondary)
                if valveHardwarePresent || controllers.steamAccessDenied || model.settings.macControllerProfile == .steam {
                    if !inputMonitoringGranted {
                        Text("macOS requires Input Monitoring to read native reports from the Steam Controller. Allow Swiftlight in Privacy & Security, then reopen it if macOS asks.")
                        Button("Allow Steam Controller Access…") {
                            inputMonitoringGranted = MacSteamControllerAccess.requestAccess()
                            if !inputMonitoringGranted,
                               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                                openURL(url)
                            }
                        }
                    } else if controllers.steamAccessDenied {
                        Text("Input Monitoring is enabled. If controller access is still blocked, quit and reopen Swiftlight and reconnect.")
                    }
                    if let last = controllers.lastSteamProfile {
                        LabeledContent("Last Steam Controller profile requested", value: last.label)
                    }
                }
                #if compiler(>=6.4)
                if #available(macOS 27, *) {
                    Button("Configure Controller Home Button…") {
                        do {
                            try GCControllerHomeButtonSettingsManager().openControllerHomeButtonSettings(for: .customizeInAppAction)
                        } catch {
                            showHomeButtonInstructions = true
                        }
                    }
                }
                #endif
                if showHomeButtonInstructions {
                    Text("In System Settings → Game Controllers → Home Button Overrides, add Swiftlight.")
                }
            }
            StreamAdvancedSettingsSection(settings: $model.settings)
            Section {
                Text("Stream quality, video, audio, presentation and network preference changes apply on the next connection. Sunshine uses the host's configured display modes; Apollo may provide a virtual display when permitted.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Save for This Computer") { model.saveSettings() }.swiftlightGlassButton(prominent: true).disabled(model.selectedHost == nil)
                    Button("Use as Global Defaults") { model.saveSettings(asDefault: true) }.swiftlightGlassButton()
                }
            }
            AppBuildIdentitySection()
        }.formStyle(.grouped)
            .onAppear { refreshControllerAccess() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshControllerAccess()
            }
    }

    private func refreshControllerAccess() {
        valveHardwarePresent = MacSteamControllerAccess.hardwarePresent
        inputMonitoringGranted = MacSteamControllerAccess.authorized
    }
}

#endif
