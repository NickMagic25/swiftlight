import Foundation
import GameController
import Testing
import SwiftlightCore
import SwiftlightTransport
@testable import SwiftlightApp
import MoonlightControllerCore
import MoonlightAppleControllers

/// Snapshot controllers exercise the production routing/lifecycle without a
/// physical controller, an active streaming host, or synthetic UIKit key input.
@Suite(.serialized) @MainActor struct ControllerHubTests {
    /// GameStream capability bits for a GameController route (Limelight.h LI_CCAP_*): trigger
    /// rumble (0x04) is advertised only for a route reporting trigger actuators.
    @Test func genericCapabilitiesAdvertiseTriggerRumbleOnlyWhereTheRouteHasIt() {
        func bits(_ features: ControllerDevice.Features) -> UInt16 {
            let device = ControllerDevice(route: .gameController, kind: .xbox, features: features, buttons: [.a])
            return ControllerHub.capabilities(device, .complete(device), family: .xbox)
        }
        #expect(bits([.analogTriggers, .rumble, .triggerRumble, .battery]) == 0x01 | 0x02 | 0x04 | 0x40)
        #expect(bits([.analogTriggers, .rumble, .battery]) == 0x01 | 0x02 | 0x40)
        #expect(bits([.analogTriggers]) == 0x01)
    }

    /// The touchpad and light bits follow the route's own report, not the controller family.
    @Test func dualSenseCapabilitiesAdvertiseOnlyWhatTheRouteDrives() {
        func bits(_ features: ControllerDevice.Features) -> UInt16 {
            let device = ControllerDevice(route: .gameController, kind: .dualSense, features: features, buttons: [.a, .touchpad])
            return ControllerHub.capabilities(device, .complete(device), family: .playStation)
        }
        #expect(bits([.analogTriggers, .rumble, .touchSurface, .light, .adaptiveTriggers]) == 0x01 | 0x02 | 0x08 | 0x80)
        #expect(bits([.analogTriggers, .rumble]) == 0x01 | 0x02, "no touchpad or light reported, none advertised")
        let device = ControllerDevice(route: .gameController, kind: .dualSense, features: [.touchSurface], buttons: [.a])
        var hidden = ControllerPresentation.complete(device); hidden.touch = .none
        #expect(ControllerHub.capabilities(device, hidden, family: .playStation) == 0, "a touchpad not presented is not advertised")
    }

    /// Host trigger blocks decode per valid side; anything without an equivalent turns that
    /// trigger off instead of leaving an old effect or approximating.
    @Test func hostAdaptiveTriggerBlocksDecodeEachValidSide() {
        let weapon: [UInt8] = [0x44, 0, 4, 0, 0, 0, 0, 0, 0, 0], zero = [UInt8](repeating: 0, count: 10)
        let expected = AdaptiveTriggerEffect.weapon(start: Float(2) / 9, end: Float(6) / 9, strength: 0.625)
        #expect(ControllerHub.adaptiveTriggers(flags: 0x08, leftType: 0x25, left: weapon, rightType: 0x25, right: weapon)
                == .adaptiveTriggers(left: expected, right: nil))
        #expect(ControllerHub.adaptiveTriggers(flags: 0x0C, leftType: 0x22, left: weapon, rightType: 0x25, right: weapon)
                == .adaptiveTriggers(left: .off, right: expected), "bow has no equivalent")
        #expect(ControllerHub.adaptiveTriggers(flags: 0x04, leftType: 0x25, left: weapon, rightType: 0x21, right: [0, 4] + zero.dropLast(2))
                == .adaptiveTriggers(left: nil, right: .off), "a malformed block")
        #expect(ControllerHub.adaptiveTriggers(flags: 0x03, leftType: 0x25, left: weapon, rightType: 0x25, right: weapon) == nil)
    }

    /// The effect blocks ModdedZone's controller tester writes (mz-controller-tester.js
    /// `effStiff`, `effClick`, `effBuzz`: a type byte, then the 10-byte payload), as the host
    /// relays them to both triggers.
    @Test func theTestersStiffAndBuzzPlayAndItsClickIsTurnedOff() {
        func block(_ bytes: [UInt8]) -> (UInt8, [UInt8]) {
            let full = bytes + [UInt8](repeating: 0, count: 11 - bytes.count)
            return (full[0], Array(full[1...]))
        }
        let stiff = block([0x01, 0x00, 0xFF]), click = block([0x02, 0x50, 0xA0])
        let buzz = block([0x26, 0xFF, 0x03, 0xFF, 0xFF, 0xFF, 0x3F, 0, 0, 40])
        let full = AdaptiveTriggerEffect.feedback(strengths: [Float](repeating: 1, count: 10))
        #expect(ControllerHub.adaptiveTriggers(flags: 0x0C, leftType: stiff.0, left: stiff.1, rightType: stiff.0, right: stiff.1)
                == .adaptiveTriggers(left: full, right: full), "Stiff: full force over the whole travel")
        #expect(ControllerHub.adaptiveTriggers(flags: 0x0C, leftType: buzz.0, left: buzz.1, rightType: buzz.0, right: buzz.1)
                == .adaptiveTriggers(left: .vibration(amplitudes: [Float](repeating: 1, count: 10), frequency: Float(40) / 255),
                                     right: .vibration(amplitudes: [Float](repeating: 1, count: 10), frequency: Float(40) / 255)))
        #expect(ControllerHub.adaptiveTriggers(flags: 0x0C, leftType: click.0, left: click.1, rightType: click.0, right: click.1)
                == .adaptiveTriggers(left: .off, right: .off), "Click (simple weapon) has no evidenced equivalent")
    }

    /// Share and paddles reach the host arrival as the controller reports them.
    @Test func anXboxArrivalCarriesShareAndPaddleBits() {
        let device = ControllerDevice(route: .gameController, kind: .xbox, features: [.analogTriggers],
                                      buttons: [.a, .misc, .paddle1, .paddle2, .paddle3, .paddle4])
        let presentation = ControllerHub.presentation(device, profile: .automatic)
        #expect(device.buttons.intersection(presentation.buttons).rawValue == 0x1000 | 0x200000 | 0x0F0000)
        #expect(ControllerHub.family(device, profile: .automatic) == .xbox)
    }

    /// MR22 hardware report: Auto Detect did not pick Steam for a Steam Controller. On every
    /// route a Steam Controller reaches the host by, Auto Detect must announce exactly what the
    /// manual Steam profile announces: the same family, presentation and capability bits. This
    /// pins the client policy; it does not establish what a host does with the arrival.
    @Test func autoDetectAnnouncesASteamControllerExactlyAsTheSteamProfileDoes() {
        let gameController = ControllerDevice(route: .gameController, kind: .steamController,
                                              features: [.analogTriggers, .rumble, .motion, .battery],
                                              buttons: [.a, .b, .x, .y, .leftShoulder, .rightShoulder, .guide])
        let routes = [gameController] + [SteamControllerAttributes.Transport.usb, .bluetooth, .puck].map { transport in
            ControllerDevice(route: .nativeSteam(transport), kind: .steamController,
                             features: ControllerDevice.Features([.analogTriggers, .rumble, .touchpads, .motion, .battery,
                                                                  .steamHaptics, .steamAttributes])
                                .union(transport == .bluetooth ? .steamSettings : []),
                             buttons: ControllerButtons(rawValue: SteamControllerReport.supportedButtons))
        }
        for device in routes {
            let automatic = ControllerHub.family(device, profile: .automatic)
            #expect(automatic == .steam, "\(device.route) is detected as Steam")
            #expect(automatic == ControllerHub.family(device, profile: .steam))
            let autoPresentation = ControllerHub.presentation(device, profile: .automatic)
            #expect(autoPresentation == ControllerHub.presentation(device, profile: .steam))
            #expect(ControllerHub.capabilities(device, autoPresentation, family: automatic)
                    == ControllerHub.capabilities(device, ControllerHub.presentation(device, profile: .steam), family: .steam))
        }
    }

    @Test func changingMenuOwnerRetiresOldCallbacksAndOwnerSpecificClear() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let hub = ControllerHub(controllerProvider: { [controller] })
        let oldOwner = UUID(), newOwner = UUID()
        var oldActions: [MenuControllerAction] = [], actions: [MenuControllerAction] = []
        hub.setMenuHandler(owner: oldOwner) { oldActions.append($0) }
        let retiredCallback = try #require(pad.valueChangedHandler)
        hub.setMenuHandler(owner: newOwner) { actions.append($0) }
        defer { hub.clearMenuHandler(owner: newOwner) }
        hub.clearMenuHandler(owner: oldOwner)
        set(pad.buttonA, value: 1, in: pad)
        retiredCallback(pad, pad.buttonA)
        #expect(oldActions.isEmpty && actions.isEmpty)
        pad.valueChangedHandler?(pad, pad.buttonA)
        #expect(actions == [.activate])
    }

    // R2-4: a held direction kept repeating only until another controller connected. The
    // hotplug refresh advanced the manager generation; the repeat task returned without
    // clearing itself, and the finished task blocked every later schedule.
    @Test func heldMenuDirectionKeepsRepeatingAfterAnotherControllerConnects() async throws {
        let first = GCController.withExtendedGamepad()
        let pad = try #require(first.extendedGamepad)
        var devices = [first]
        let hub = ControllerHub(controllerProvider: { devices })
        let owner = UUID()
        var moves = 0
        hub.setMenuHandler(owner: owner) { if case .move = $0 { moves += 1 } }
        defer { hub.clearMenuHandler(owner: owner) }
        let callback = try #require(pad.valueChangedHandler)
        pad.valueChangedHandler = nil; pad.dpad.setValueForXAxis(0, yAxis: 1); pad.valueChangedHandler = callback
        callback(pad, pad.dpad)
        try await Task.sleep(for: .milliseconds(620))
        #expect(moves >= 2, "the held direction repeats")
        devices.append(GCController.withExtendedGamepad())
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: devices.last!)
        try await Task.sleep(for: .milliseconds(80))
        let afterHotplug = moves
        try await Task.sleep(for: .milliseconds(420))
        #expect(moves > afterHotplug, "the repeat continues after the hotplug")
        // Releasing the direction ends the repeat.
        let current = try #require(pad.valueChangedHandler)
        pad.valueChangedHandler = nil; pad.dpad.setValueForXAxis(0, yAxis: 0); pad.valueChangedHandler = current
        current(pad, pad.dpad)
        let released = moves
        try await Task.sleep(for: .milliseconds(300))
        #expect(moves == released)
    }

    @Test func clearedMenuRouteCannotReceiveAQueuedCallback() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let hub = ControllerHub(controllerProvider: { [controller] })
        let owner = UUID()
        var actions: [MenuControllerAction] = []
        hub.setMenuHandler(owner: owner) { actions.append($0) }
        let retiredCallback = try #require(pad.valueChangedHandler)
        hub.clearMenuHandler(owner: owner)
        #expect(pad.valueChangedHandler == nil)
        set(pad.buttonA, value: 1, in: pad)
        retiredCallback(pad, pad.buttonA)
        #expect(actions.isEmpty)
        #expect(controller.playerIndex == .indexUnset)
    }

    @Test func streamCaptureHasExclusivePriorityAndRestoresMenuSafely() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let originalQueue = DispatchQueue(label: "net.swiftlight.tests.controller")
        controller.handlerQueue = originalQueue
        pad.buttonA.preferredSystemGestureState = .enabled
        let homeGesture = pad.buttonHome?.preferredSystemGestureState
        let hub = ControllerHub(controllerProvider: { [controller] })
        let owner = UUID()
        var actions: [MenuControllerAction] = []
        hub.setMenuHandler(owner: owner) { actions.append($0) }
        defer { hub.stop(); hub.clearMenuHandler(owner: owner) }
        let oldMenuCallback = try #require(pad.valueChangedHandler)
        hub.start(transport: try makeTransport())
        #expect(pad.buttonA.preferredSystemGestureState == .disabled)
        #expect(pad.buttonHome?.preferredSystemGestureState == .disabled)
        let oldStreamCallback = try #require(pad.valueChangedHandler)
        set(pad.buttonA, value: 1, in: pad)
        oldMenuCallback(pad, pad.buttonA)
        oldStreamCallback(pad, pad.buttonA)
        #expect(actions.isEmpty)
        hub.stop()
        #expect(pad.buttonA.preferredSystemGestureState == .enabled)
        #expect(pad.buttonHome?.preferredSystemGestureState == homeGesture)
        // A held at capture release must not select a menu item automatically.
        oldStreamCallback(pad, pad.buttonA)
        pad.valueChangedHandler?(pad, pad.buttonA)
        #expect(actions.isEmpty)
        set(pad.buttonA, value: 0, in: pad); pad.valueChangedHandler?(pad, pad.buttonA)
        set(pad.buttonA, value: 1, in: pad); pad.valueChangedHandler?(pad, pad.buttonA)
        #expect(actions == [.activate])
        hub.clearMenuHandler(owner: owner)
        #expect(controller.handlerQueue === originalQueue)
    }

    @Test func receivedGuideEdgesPreserveOtherGameplayInputs() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let home = try #require(pad.buttonHome)
        let transport = try makeTransport()
        let samples = SampleLog()
        let hub = ControllerHub(controllerProvider: { [controller] }, output: { SampleOutput($0, samples) })
        hub.start(transport: transport)
        defer { hub.stop() }
        samples.values.removeAll()
        set(pad.buttonA, value: 1, in: pad)
        set(pad.leftTrigger, value: 0.5, in: pad)
        set(pad.leftThumbstick.xAxis, value: 0.25, in: pad)
        // These are framework-delivered Home edges. Snapshot controllers do not
        // exercise the system's single/double-press gesture recognizer.
        set(home, value: 1, in: pad); pad.valueChangedHandler?(pad, home)
        set(home, value: 0, in: pad); pad.valueChangedHandler?(pad, home)
        #expect(samples.values == [
            .init(transport: ObjectIdentifier(transport), index: 0, activeMask: 1,
                  input: .init(buttons: [.a, .guide], leftTrigger: 0.5, leftX: 0.25)),
            .init(transport: ObjectIdentifier(transport), index: 0, activeMask: 1,
                  input: .init(buttons: [.a], leftTrigger: 0.5, leftX: 0.25))])
    }

    #if os(macOS)
    @Test func steamPhysicalHomeStaysClaimedWithoutAFrameworkInputSlot() throws {
        let controller = SteamHomeOnlyController()
        let home = try #require(controller.physicalInputProfile.buttons[GCInputButtonHome])
        #expect(controller.extendedGamepad == nil)
        home.preferredSystemGestureState = .enabled
        let devices = ControllerList([controller])
        let samples = SampleLog()
        let hub = ControllerHub(controllerProvider: { devices.values }, output: { SampleOutput($0, samples) })
        hub.start(transport: try makeTransport())
        defer { hub.stop() }
        #expect(home.preferredSystemGestureState == .disabled)
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: controller)
        #expect(home.preferredSystemGestureState == .disabled)
        #expect(samples.values.isEmpty)
        devices.values = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: controller)
        #expect(home.preferredSystemGestureState == .enabled)
        devices.values = [controller]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: controller)
        #expect(home.preferredSystemGestureState == .disabled)
        hub.stop()
        #expect(home.preferredSystemGestureState == .enabled)
    }
    #endif

    @Test func guideIsIgnoredByTheMenuRoute() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let home = try #require(pad.buttonHome)
        let originalGesture = home.preferredSystemGestureState
        let samples = SampleLog()
        var actions: [MenuControllerAction] = []
        let hub = ControllerHub(controllerProvider: { [controller] }, output: { SampleOutput($0, samples) })
        let owner = UUID()
        hub.setMenuHandler(owner: owner) { actions.append($0) }
        defer { hub.clearMenuHandler(owner: owner) }
        set(home, value: 1, in: pad); pad.valueChangedHandler?(pad, home)
        set(home, value: 0, in: pad); pad.valueChangedHandler?(pad, home)
        #expect(actions.isEmpty && samples.values.isEmpty)
        #expect(home.preferredSystemGestureState == originalGesture)
        set(home, value: 1, in: pad)
        set(pad.buttonA, value: 1, in: pad); pad.valueChangedHandler?(pad, pad.buttonA)
        #expect(actions == [.activate])
        #expect(samples.values.isEmpty)
    }

    @Test func heldGuideAndRetiredCallbacksCannotLeakIntoResumedCapture() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let home = try #require(pad.buttonHome)
        let originalGesture = home.preferredSystemGestureState
        let firstTransport = try makeTransport(), resumedTransport = try makeTransport()
        let samples = SampleLog()
        let hub = ControllerHub(controllerProvider: { [controller] }, output: { SampleOutput($0, samples) })
        set(home, value: 1, in: pad)
        hub.start(transport: firstTransport)
        defer { hub.stop() }
        let retiredCallback = try #require(pad.valueChangedHandler)
        retiredCallback(pad, home)
        #expect(samples.values.count == 2 && samples.values.allSatisfy { $0.input == .neutral })
        hub.stop()
        #expect(home.preferredSystemGestureState == originalGesture)
        hub.start(transport: resumedTransport)
        #expect(home.preferredSystemGestureState == .disabled)
        #expect(samples.values.last?.input == .neutral)
        samples.values.removeAll()
        set(home, value: 0, in: pad); retiredCallback(pad, home)
        #expect(samples.values.isEmpty)
        pad.valueChangedHandler?(pad, home)
        set(home, value: 1, in: pad); retiredCallback(pad, home)
        #expect(samples.values.count == 1)
        pad.valueChangedHandler?(pad, home)
        #expect(samples.values == [
            .init(transport: ObjectIdentifier(resumedTransport), index: 0, activeMask: 1, input: .neutral),
            .init(transport: ObjectIdentifier(resumedTransport), index: 0, activeMask: 1, input: .init(buttons: [.guide]))])
    }

    @Test func guideHotRemovalSendsNeutralAndRestoresGesturePreferences() throws {
        let controller = GCController.withExtendedGamepad(), replacement = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad), replacementPad = try #require(replacement.extendedGamepad)
        let home = try #require(pad.buttonHome), replacementHome = try #require(replacementPad.buttonHome)
        let originalGesture = home.preferredSystemGestureState
        let replacementGesture = replacementHome.preferredSystemGestureState
        let devices = ControllerList([controller])
        let transport = try makeTransport()
        let samples = SampleLog()
        let hub = ControllerHub(controllerProvider: { devices.values }, output: { SampleOutput($0, samples) })
        hub.start(transport: transport)
        defer { hub.stop() }
        set(home, value: 1, in: pad); pad.valueChangedHandler?(pad, home)
        #expect(samples.values.last?.input.buttons == [.guide])
        let retiredCallback = try #require(pad.valueChangedHandler)
        samples.values.removeAll()
        devices.values = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: controller)
        #expect(samples.values == [.init(transport: ObjectIdentifier(transport), index: 0, activeMask: 0, input: .neutral)])
        #expect(home.preferredSystemGestureState == originalGesture)
        #expect(pad.valueChangedHandler == nil && controller.playerIndex == .indexUnset)
        retiredCallback(pad, home)
        #expect(samples.values.count == 1)
        // A replacement holding Home cannot inherit the removed player's press.
        set(replacementHome, value: 1, in: replacementPad)
        devices.values = [replacement]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: replacement)
        #expect(replacementHome.preferredSystemGestureState == .disabled)
        #expect(samples.values.last == .init(transport: ObjectIdentifier(transport), index: 0, activeMask: 1, input: .neutral))
        replacementPad.valueChangedHandler?(replacementPad, replacementHome)
        #expect(samples.values.last?.input == .neutral)
        set(replacementHome, value: 0, in: replacementPad); replacementPad.valueChangedHandler?(replacementPad, replacementHome)
        set(replacementHome, value: 1, in: replacementPad); replacementPad.valueChangedHandler?(replacementPad, replacementHome)
        #expect(samples.values.last?.input.buttons == [.guide])
        hub.stop()
        #expect(replacementHome.preferredSystemGestureState == replacementGesture)
    }

    @Test func hotPlugKeepsSurvivingPlayerIndicesAndRetiresOldDeviceCallbacks() throws {
        let first = GCController.withExtendedGamepad(), second = GCController.withExtendedGamepad()
        let replacement = GCController.withExtendedGamepad()
        let unsupported = GCController.withMicroGamepad()
        // Apple snapshot factories default playerIndex to raw 0, unlike an
        // unassigned physical fixture. Seed the ignored device explicitly.
        #expect(unsupported.extendedGamepad == nil)
        unsupported.playerIndex = .indexUnset
        let devices = ControllerList([unsupported, first, second])
        let hub = ControllerHub(controllerProvider: { devices.values })
        let owner = UUID()
        var actions: [MenuControllerAction] = []
        hub.setMenuHandler(owner: owner) { actions.append($0) }
        defer { hub.clearMenuHandler(owner: owner) }
        #expect(unsupported.playerIndex == .indexUnset)
        #expect(first.playerIndex == .index1 && second.playerIndex == .index2)
        let pad = try #require(first.extendedGamepad)
        let retiredCallback = try #require(pad.valueChangedHandler)
        devices.values = [second, replacement]
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: first)
        #expect(second.playerIndex == .index2 && replacement.playerIndex == .index1)
        #expect(first.playerIndex == .indexUnset && pad.valueChangedHandler == nil)
        set(pad.buttonA, value: 1, in: pad); retiredCallback(pad, pad.buttonA)
        #expect(actions.isEmpty)
    }

    @Test func controllerLimitCountsOnlySupportedProfiles() {
        let unsupported = GCController.withMicroGamepad()
        let controllers = (0..<5).map { _ in GCController.withExtendedGamepad() }
        #expect(unsupported.extendedGamepad == nil)
        unsupported.playerIndex = .indexUnset
        for controller in controllers { controller.playerIndex = .indexUnset }
        let hub = ControllerHub(controllerProvider: { [unsupported] + controllers })
        let owner = UUID()
        hub.setMenuHandler(owner: owner) { _ in }
        defer { hub.clearMenuHandler(owner: owner) }
        #expect(unsupported.playerIndex == .indexUnset)
        #expect(controllers.map(\.playerIndex) == [.index1, .index2, .index3, .index4, .indexUnset])
    }

    @Test func rumbleDiagnosticsNameTheMissingRouteWithoutChangingIt() throws {
        let lines = DiagnosticLines()
        let diagnostics = RumbleDiagnostics(enabled: true, interval: .seconds(3600), emit: lines.append)
        let hub = ControllerHub(controllerProvider: { [] }, rumbleDiagnostics: diagnostics)
        hub.rumble(index: 0, low: 100, high: 0)
        hub.start(transport: try makeTransport())
        defer { hub.stop() }
        hub.rumble(index: 3, low: 100, high: 0)
        hub.rumble(index: 3, low: 0, high: 0)
        diagnostics.flush()
        #expect(lines.values.count == 2)
        #expect(lines.values.first?.contains("route steam-hid 0 gc-haptics 0 no-stream 1 no-output 0") == true)
        #expect(lines.values.last?.hasPrefix("rumble slot 3: callbacks start 1 stop 1") == true)
        #expect(lines.values.last?.contains("no-stream 0 no-output 2; hid delivered 0 dropped 0") == true)
    }

    private final class DiagnosticLines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] { lock.withLock { stored } }
        func append(_ line: String) { lock.withLock { stored.append(line) } }
    }

    private func makeTransport() throws -> StreamTransport {
        let configuration = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
        return try StreamTransport(configuration: configuration,
            callbacks: .init(setup: { _ in true }, video: { _ in true }, event: { _ in }))
    }

    private func set(_ button: GCControllerButtonInput, value: Float, in pad: GCExtendedGamepad) {
        // Invoke the captured production callback explicitly at each boundary;
        // snapshot write delivery must not make these assertions timing-dependent.
        let callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; button.setValue(value); pad.valueChangedHandler = callback
    }

    private func set(_ axis: GCControllerAxisInput, value: Float, in pad: GCExtendedGamepad) {
        let callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; axis.setValue(value); pad.valueChangedHandler = callback
    }
}

/// A controller state as it reaches the transport.
private struct WireState: Equatable {
    var buttons: ControllerButtons, leftTrigger: UInt8, rightTrigger: UInt8, leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16
    init(_ state: ControllerInputState) {
        self.init(buttons: state.buttons.rawValue, leftTrigger: state.leftTrigger, rightTrigger: state.rightTrigger,
                  leftX: state.leftX, leftY: state.leftY, rightX: state.rightX, rightY: state.rightY)
    }
    init(buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8, leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) {
        self.buttons = ControllerButtons(rawValue: buttons)
        self.leftTrigger = leftTrigger; self.rightTrigger = rightTrigger
        self.leftX = leftX; self.leftY = leftY; self.rightX = rightX; self.rightY = rightY
    }
    static let neutral = WireState(ControllerInputState.neutral)
}

private struct ControllerSentSample: Equatable {
    let transport: ObjectIdentifier
    let index: UInt8
    let activeMask: UInt16
    let input: WireState
    init(transport: ObjectIdentifier, index: UInt8, activeMask: UInt16, input: ControllerInputState) {
        self.init(transport: transport, index: index, activeMask: activeMask, wire: WireState(input))
    }
    init(transport: ObjectIdentifier, index: UInt8, activeMask: UInt16, wire: WireState) {
        self.transport = transport; self.index = index; self.activeMask = activeMask; self.input = wire
    }
}

private final class SampleLog { var values: [ControllerSentSample] = [] }

/// Each stream's transport output, recording the controller states it is sent.
private final class SampleOutput: SteamControllerOutput {
    let transport: ObjectIdentifier, log: SampleLog
    init(_ transport: StreamTransport, _ log: SampleLog) { self.transport = ObjectIdentifier(transport); self.log = log }
    func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> ControllerDelivery { .accepted }
    func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                    leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) -> ControllerDelivery {
        log.values.append(.init(transport: transport, index: index, activeMask: activeMask,
                                wire: .init(buttons: buttons, leftTrigger: leftTrigger, rightTrigger: rightTrigger,
                                            leftX: leftX, leftY: leftY, rightX: rightX, rightY: rightY)))
        return .accepted
    }
    func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> ControllerDelivery { .accepted }
    func controllerMotion(index: UInt8, sensor: MotionSensor, x: Float, y: Float, z: Float) -> ControllerDelivery { .accepted }
    func controllerBattery(index: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamControllerAttributes(index: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
}

@MainActor private final class ControllerList {
    var values: [GCController]
    init(_ values: [GCController]) { self.values = values }
}

#if os(macOS)
private final class SteamHomeOnlyController: GCController {
    private let homeButtonSource = GCController.withExtendedGamepad()
    override var vendorName: String? { "Steam Controller" }
    override var physicalInputProfile: GCPhysicalInputProfile { homeButtonSource.physicalInputProfile }
    override var extendedGamepad: GCExtendedGamepad? { nil }
}
#endif
