import Foundation
import Combine
import OSLog
import GameController
import SwiftlightCore
import SwiftlightTransport
import MoonlightControllerCore
import MoonlightAppleControllers

/// The host-facing controller calls of one stream (the transport outside tests).
protocol SteamControllerOutput {
    func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> ControllerDelivery
    @discardableResult func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                                       leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) -> ControllerDelivery
    func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> ControllerDelivery
    @discardableResult func controllerMotion(index: UInt8, sensor: MotionSensor, x: Float, y: Float, z: Float) -> ControllerDelivery
    @discardableResult func controllerBattery(index: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery
    @discardableResult func steamControllerAttributes(index: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery
}

extension StreamTransport: SteamControllerOutput {}

/// Swiftlight's controller glue. The package's `ControllerManager` owns devices, sessions,
/// admission and cleanup; this hub binds a session to the current stream's transport, presents
/// controllers as the user's chosen host profile, drives local menu navigation, and keeps the
/// app's diagnostics and failure presentation.
@MainActor final class ControllerHub: ObservableObject {
    /// The app's hub: the only one that holds a DualSense's own HID interface (macOS).
    static let shared = ControllerHub(platformDualSenseHID: true)
    private let manager: ControllerManager
    private let rumbleDiagnostics: RumbleDiagnostics
    private let controllerDiagnostics: ControllerDiagnostics
    private var transport: StreamTransport?
    private var session: ControllerSession?
    private var profile = MacControllerProfile.automatic
    @Published private(set) var steamAccessDenied = false
    @Published private(set) var lastSteamProfile: MacControllerProfile?
    private let steamLog = Logger(subsystem: "net.edrisil.swiftlight", category: "SteamController")
    private let dualSenseLog = Logger(subsystem: "net.edrisil.swiftlight", category: "DualSense")
    /// Creates this platform's native source for one session, or nil where none is available.
    private let nativeSourceFactory: @MainActor (RumbleDiagnostics, @escaping @Sendable (NativeSteamControllerEvent) -> Void)
        -> (any NativeSteamControllerSource)?
    private var navigation: [Int: ControllerMenuInputState] = [:]
    private var menuOwner: UUID?
    private var menuHandler: (@MainActor (MenuControllerAction) -> Void)?
    private var repeatTask: Task<Void, Never>?
    /// Host-facing controller events for a transport (the transport itself outside tests).
    private let output: @MainActor (StreamTransport) -> any SteamControllerOutput
    private let inputAvailable: @MainActor (StreamTransport) -> Bool
    /// Releases the stream's input; false while the bridge still owes a rejected gyro zero.
    private let releaseInputs: @MainActor (StreamTransport) -> Bool

    init(controllerProvider: @escaping @MainActor () -> [GCController] = { GCController.controllers() },
         rumbleDiagnostics: RumbleDiagnostics = .shared,
         controllerDiagnostics: ControllerDiagnostics = .shared,
         nativeSourceFactory: @escaping @MainActor (RumbleDiagnostics, @escaping @Sendable (NativeSteamControllerEvent) -> Void)
            -> (any NativeSteamControllerSource)? = { ControllerHub.platformNativeSource(diagnostics: $0, publish: $1) },
         output: @escaping @MainActor (StreamTransport) -> any SteamControllerOutput = { $0 },
         inputAvailable: @escaping @MainActor (StreamTransport) -> Bool = { $0.controllerInputAvailable },
         releaseInputs: @escaping @MainActor (StreamTransport) -> Bool = { $0.releaseAllInputs() },
         pausedRetryDelays: [Double] = [0.05, 0.1, 0.2, 0.4, 0.8, 1, 1, 1, 1, 1],
         platformDualSenseHID: Bool = false) {
        manager = ControllerManager(controllerProvider: controllerProvider, neutralizationRetryDelays: pausedRetryDelays,
                                    platformDualSenseHID: platformDualSenseHID)
        self.releaseInputs = releaseInputs
        self.nativeSourceFactory = nativeSourceFactory
        self.output = output
        self.inputAvailable = inputAvailable
        self.rumbleDiagnostics = rumbleDiagnostics
        self.controllerDiagnostics = controllerDiagnostics
        manager.onEvent = { [weak self] event in self?.handle(event) }
    }

    /// Input admission is paused (focus loss); every controller stays attached to the stream.
    var paused: Bool { manager.paused }

    // MARK: Menu navigation

    func setMenuHandler(owner: UUID, handler: @escaping @MainActor (MenuControllerAction) -> Void) {
        let changedOwner = menuOwner != owner
        menuOwner = owner; menuHandler = handler
        if changedOwner, transport == nil { navigation = [:] }
        manager.setLocalInputHandler({ [weak self] index, input in self?.local(index, input) }, reset: changedOwner)
    }

    func clearMenuHandler(owner: UUID) {
        guard menuOwner == owner else { return }
        menuOwner = nil; menuHandler = nil
        repeatTask?.cancel(); repeatTask = nil
        navigation = [:]
        manager.setLocalInputHandler(nil)
    }

    private func local(_ index: Int, _ input: ControllerManager.LocalInput) {
        switch input {
        case .attached(let held):
            navigation[index] = .init(held: held)
        case .removed:
            navigation[index] = nil
        case .changed(let state):
            guard menuHandler != nil, var navigationState = navigation[index] else { break }
            let actions = navigationState.consume(state, at: ProcessInfo.processInfo.systemUptime)
            navigation[index] = navigationState
            deliver(actions, generation: manager.generation)
        }
        scheduleRepeatIfNeeded()
    }

    private func deliver(_ actions: [MenuControllerAction], generation callbackGeneration: UInt64) {
        for action in actions {
            guard manager.generation == callbackGeneration, manager.deliversLocalInput, let menuHandler else { return }
            menuHandler(action)
        }
    }

    private func scheduleRepeatIfNeeded() {
        guard transport == nil, menuHandler != nil, navigation.values.contains(where: \.isRepeating) else {
            repeatTask?.cancel(); repeatTask = nil; return
        }
        guard repeatTask == nil else { return }
        // The repeat belongs to the held directions, not to one callback generation: a hotplug
        // refresh keeps a surviving controller's navigation state, so its repeat continues. A
        // removed controller's state is dropped, and an owner change re-seeds every state.
        // Every exit that is not a cancellation clears the task, so the next hold schedules again.
        repeatTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                guard let self else { return }
                guard self.transport == nil, self.menuHandler != nil else { self.repeatTask = nil; return }
                let now = ProcessInfo.processInfo.systemUptime
                for index in self.navigation.keys.sorted() {
                    guard var state = self.navigation[index] else { continue }
                    let action = state.repeatAction(at: now)
                    self.navigation[index] = state
                    if let action { self.deliver([action], generation: self.manager.generation) }
                }
                if Task.isCancelled { return }
                if !self.navigation.values.contains(where: \.isRepeating) {
                    self.repeatTask = nil; return
                }
            }
        }
    }

    // MARK: Stream

    func start(transport: StreamTransport, profile: MacControllerProfile = .automatic) {
        guard self.transport !== transport else { session?.resume(); return }
        let old = self.transport
        if let old, cleanupFailure?.transport === old { cleanupFailure = nil }
        repeatTask?.cancel(); repeatTask = nil
        self.profile = profile
        self.transport = transport
        let sink = TransportControllerSink(output: output(transport), transport: transport, profile: profile,
                                           releaseInputs: releaseInputs, hub: self, diagnostics: controllerDiagnostics)
        let diagnostics = rumbleDiagnostics
        let factory = nativeSourceFactory
        session = manager.begin(sink: sink, presentation: { Self.presentation($0, profile: profile) },
                                nativeSource: { publish in factory(diagnostics, publish) })
        // The previous stream's transport releases what it still holds.
        old?.releaseAllInputs()
        transportBecameReady(transport)
    }

    func transportBecameReady(_ transport: StreamTransport) {
        if self.transport === transport, inputAvailable(transport) { session?.transportReady() }
    }

    static func platformNativeSource(diagnostics: RumbleDiagnostics,
                                     publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) -> (any NativeSteamControllerSource)? {
        #if os(macOS)
        MacSteamControllerReader(diagnostics: { ControllerHub.record($0, diagnostics) }, publish: publish)
        #elseif os(iOS)
        SteamControllerBluetoothModel.central.makeSource(publish: publish)
        #else
        nil
        #endif
    }

    /// Focus loss or an in-app input pause. The stream keeps every controller attached; held
    /// controls, touches and gyro are neutralized. `start` with the same transport resumes;
    /// `stop` ends the stream's controllers.
    func pause() {
        guard transport != nil else { return }
        session?.pause()
    }

    /// End of the stream: detach every controller and discard the stream's ownership state.
    /// An independently owned menu route stays. The native source's cleanup completes later.
    func stop() {
        guard let transport else { return }
        if cleanupFailure?.transport === transport { cleanupFailure = nil }
        session?.end()
        session = nil
        // Terminal release; the bridge retires any zero still owed when the stream stops.
        transport.releaseAllInputs()
        self.transport = nil
        scheduleRepeatIfNeeded()
    }

    /// Retries owed neutralization now. Returns true while something is still owed.
    @discardableResult func retryPausedNeutralization() -> Bool { session?.retryOwedNeutralization() ?? false }

    /// The session of the current stream, for tests that observe its quiescence.
    var currentSession: ControllerSession? { session }

    // MARK: Input cleanup failure

    /// The coordinator's handler for a stream whose input could not be neutralized. Called at
    /// most once per transport.
    func onInputCleanupFailure(of transport: StreamTransport, _ handler: @escaping @MainActor () -> Void) {
        cleanupFailure = CleanupFailure(transport: transport, handler: handler)
    }
    /// Weak: a registration never keeps a stream's transport alive.
    private struct CleanupFailure {
        weak var transport: StreamTransport?
        let handler: @MainActor () -> Void
    }
    private var cleanupFailure: CleanupFailure?
    /// Shown when a stream ends because controller input could not be neutralized. The game
    /// keeps running on the host.
    static let inputCleanupFailureMessage = "The stream was ended because controller input could not be released. The game is still running on the host; reconnect to continue."

    fileprivate func failInputCleanup(_ transport: StreamTransport) {
        steamLog.error("Controller input could not be neutralized; ending the stream")
        guard let failure = cleanupFailure, failure.transport === transport, self.transport === transport else { return }
        cleanupFailure = nil
        failure.handler()
    }

    // MARK: Host feedback

    /// The host's sensor rate request (0x5501) for a player index; zero stops it.
    func motionState(index: Int, sensor: MotionSensor, rateHz: UInt16) {
        session?.feedback(slot: index, .motionRate(sensor, hz: rateHz))
    }

    /// Vibepollo native Steam haptic report for a player index (only sent when advertised).
    func steamHaptic(index: Int, report: [UInt8]) {
        session?.feedback(slot: index, .steamHaptic(report))
    }

    /// Vibepollo settings write for a player index (only sent to Bluetooth LE links that advertised it).
    func steamSettings(index: Int, command: UInt8, triples: [UInt8]) {
        session?.feedback(slot: index, .steamSettings(command: command, triples: triples))
    }

    func rumble(index: Int, low: UInt16, high: UInt16) {
        let route: RumbleDiagnostics.Route = switch session?.feedback(slot: index, .rumble(low: low, high: high)) ?? .ended {
        case .accepted(.nativeSteam(let connection)): .steamHID(connection: connection)
        case .accepted(.gameController): .gameController
        // Rumble never takes the DualSense HID route; it carries trigger effects only.
        case .accepted(.nativeDualSense), .paused, .unsupported, .invalid, .detached: .noOutput
        case .ended: .noStream
        }
        rumbleDiagnostics.received(index: index, low: low, high: high, route: route)
    }

    /// Host trigger motors for a player index; only routes reporting trigger actuators perform it.
    func triggerRumble(index: Int, left: UInt16, right: UInt16) {
        session?.feedback(slot: index, .triggerRumble(left: left, right: right))
    }

    /// The host's light color for a player index; only routes reporting a light perform it.
    func controllerLight(index: Int, red: UInt8, green: UInt8, blue: UInt8) {
        session?.feedback(slot: index, .light(red: red, green: green, blue: blue))
    }

    /// DualSense adaptive trigger effects for a player index, for the triggers the host marks
    /// valid (0x08 left, 0x04 right).
    func adaptiveTriggers(index: Int, flags: UInt8, leftType: UInt8, left: [UInt8], rightType: UInt8, right: [UInt8]) {
        guard let command = Self.adaptiveTriggers(flags: flags, leftType: leftType, left: left,
                                                  rightType: rightType, right: right) else { return }
        session?.feedback(slot: index, command)
    }

    /// The feedback for a host adaptive-trigger update, or nil when it marks neither trigger.
    /// The blocks go to the controller package as the host sent them: a DualSense whose own HID
    /// interface is held receives them unchanged, and any other route decodes them there. A
    /// block that is not an effect (a wrong length, or a mode such as calibration) turns that
    /// trigger off rather than leaving an earlier effect in place.
    static func adaptiveTriggers(flags: UInt8, leftType: UInt8, left: [UInt8], rightType: UInt8, right: [UInt8]) -> ControllerFeedback? {
        func program(_ type: UInt8, _ payload: [UInt8]) -> DualSenseHID.TriggerProgram {
            DualSenseHID.TriggerProgram(mode: type, parameters: payload) ?? .off
        }
        let leftProgram = flags & 0x08 != 0 ? program(leftType, left) : nil
        let rightProgram = flags & 0x04 != 0 ? program(rightType, right) : nil
        guard leftProgram != nil || rightProgram != nil else { return nil }
        return .dualSenseTriggers(left: leftProgram, right: rightProgram)
    }

    // MARK: Package facts

    private func handle(_ event: ControllerManager.Event) {
        switch event {
        case .nativeAccessDenied:
            if !steamAccessDenied { steamAccessDenied = true }
        case .nativeAccessRestored:
            if steamAccessDenied { steamAccessDenied = false }
        case .attached(let slot, let device, _):
            guard case .nativeSteam = device.route else { return }
            lastSteamProfile = profile == .automatic ? .steam : profile
            let family = profile.family(for: .steam)
            steamLog.info("Native Steam Controller attached at player index \(slot, privacy: .public), requested family \(family.rawValue, privacy: .public)")
        case .removed:
            break
        case .hapticsFailed(let slot, let route, let code):
            rumbleDiagnostics.haptics(slot: slot, route: route.rawValue, failureCode: code)
        case .hapticsRoute(let slot, let route):
            rumbleDiagnostics.haptics(slot: slot, route: route.rawValue, failureCode: nil)
        case .dualSenseNative(let slot, let status):
            controllerDiagnostics.dualSenseNative(slot: slot, status)
            // Failures are always visible; the GameController route keeps serving the controller.
            switch status {
            case .openFailed(let code):
                dualSenseLog.error("Opening the DualSense HID interface at player index \(slot, privacy: .public) returned IOReturn \(code, privacy: .public); using GameController")
            case .outputFailed(let code):
                dualSenseLog.error("A DualSense trigger write at player index \(slot, privacy: .public) returned IOReturn \(code, privacy: .public); later trigger effects use GameController")
            case .bound, .unmatched, .removed:
                break
            }
        }
    }

    /// Safe source facts into the app's counters and log. No identifiers or input values.
    nonisolated static func record(_ fact: ControllerDiagnostic, _ diagnostics: RumbleDiagnostics) {
        let log = Logger(subsystem: "net.edrisil.swiftlight", category: "SteamController")
        switch fact {
        case .nativeRumbleRouted(let connection, let delivered): diagnostics.hidDelivery(connection: connection, delivered: delivered)
        case .nativeRumbleWritten(let connection, let nonzero, let status): diagnostics.hidWrite(connection: connection, nonzero: nonzero, status: status)
        case .hidOpenFailed(let status): log.error("Opening Steam Controller HID interfaces returned IOReturn \(status)")
        case .hidAccessDenied(let granted): log.error("macOS denied opening a Steam Controller HID interface (Input Monitoring granted: \(granted))")
        case .configureFailed: log.error("Could not configure Steam Controller desktop mapping. Retrying.")
        case .outputRetired: log.error("Steam Controller output keeps failing; retiring the link")
        }
    }

    // MARK: Host presentation (GameStream projection)

    /// The host family a physical controller is presented as under `profile`.
    static func family(_ device: ControllerDevice, profile: MacControllerProfile) -> ControllerFamily {
        let physical: ControllerFamily = switch device.kind {
        case .steamController: .steam
        case .xbox: .xbox
        case .dualSense, .dualShock4: .playStation
        case .nintendo: .nintendo
        case .other: .unknown
        }
        if case .nativeSteam = device.route { return profile.family(for: .steam) }
        return profile.family(for: physical)
    }

    /// What reaches the host: a native Steam Controller presented as another family keeps only
    /// that family's controls and facilities; GameController routes present everything they read.
    static func presentation(_ device: ControllerDevice, profile: MacControllerProfile) -> ControllerPresentation {
        guard case .nativeSteam = device.route else { return .complete(device) }
        let supported = SteamControllerReport.supportedButtons
        switch family(device, profile: profile) {
        case .steam:
            return ControllerPresentation(buttons: ControllerButtons(rawValue: supported), touch: .separatePads,
                                          motion: true, battery: true, steamAttributes: true)
        case .playStation:
            // The two physical pads are the two halves of a single virtual touchpad.
            return ControllerPresentation(buttons: ControllerButtons(rawValue: supported & 0x0030ffff), touch: .combinedSurface,
                                          motion: true, battery: true)
        default:
            return ControllerPresentation(buttons: ControllerButtons(rawValue: supported & 0x002fffff))
        }
    }

    /// GameStream capability bits; every bit names a path this route implements.
    static func capabilities(_ device: ControllerDevice, _ presentation: ControllerPresentation, family: ControllerFamily) -> UInt16 {
        let motion: UInt16 = presentation.motion && device.features.contains(.motion) ? 0x10 | 0x20 : 0 // Accelerometer, gyroscope
        let battery: UInt16 = presentation.battery && device.features.contains(.battery) ? 0x40 : 0
        guard case .nativeSteam = device.route else {
            var bits: UInt16 = device.features.contains(.analogTriggers) ? 0x01 : 0
            if device.features.contains(.rumble) { bits |= 0x02 }
            if device.features.contains(.triggerRumble) { bits |= 0x04 } // Trigger rumble
            if device.features.contains(.touchSurface), presentation.touch != .none { bits |= 0x08 } // Touchpad
            if device.features.contains(.light) { bits |= 0x80 } // RGB LED
            return bits | motion | battery
        }
        switch family {
        case .steam:
            // Native haptics 0x5504 and attributes; the settings relay only on Bluetooth LE,
            // where the controller boots with firmware defaults.
            return SteamControllerReport.steamCapabilities | motion | battery | 0x0800 | 0x4000
                | (device.features.contains(.steamSettings) ? 0x2000 : 0)
        case .playStation: return 0x01 | 0x02 | 0x08 | motion | battery // Analog triggers, rumble, touchpad
        default: return 0x01 | 0x02 // Analog triggers and rumble
        }
    }
}

/// One stream's controller session written to its transport in GameStream terms.
@MainActor private final class TransportControllerSink: ControllerSink {
    private let output: any SteamControllerOutput
    private weak var transport: StreamTransport?
    private let profile: MacControllerProfile
    private let releaseInputs: @MainActor (StreamTransport) -> Bool
    private weak var hub: ControllerHub?
    private let diagnostics: ControllerDiagnostics

    init(output: any SteamControllerOutput, transport: StreamTransport, profile: MacControllerProfile,
         releaseInputs: @escaping @MainActor (StreamTransport) -> Bool, hub: ControllerHub, diagnostics: ControllerDiagnostics) {
        self.output = output; self.transport = transport; self.profile = profile
        self.releaseInputs = releaseInputs; self.hub = hub; self.diagnostics = diagnostics
    }

    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        // Without the native relay bit (non-Steam profiles), Vibepollo converts native Steam
        // haptic commands to ordinary two-motor feedback.
        let family = ControllerHub.family(device, profile: profile)
        let buttons = device.buttons.intersection(presentation.buttons).rawValue
        let capabilities = ControllerHub.capabilities(device, presentation, family: family)
        let result = output.controllerArrival(index: slot, activeMask: slots, type: family.rawValue,
                                              buttons: buttons, capabilities: capabilities)
        diagnostics.arrival(slot: slot, device: device, family: family, buttons: buttons, capabilities: capabilities, result: result)
        return result
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        let result = output.controller(index: slot, activeMask: slots, buttons: state.buttons.rawValue, leftTrigger: state.leftTrigger,
                                       rightTrigger: state.rightTrigger, leftX: state.leftX, leftY: state.leftY,
                                       rightX: state.rightX, rightY: state.rightY)
        diagnostics.state(slot: slot, buttons: state.buttons.rawValue, result: result)
        return result
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        let result = output.controllerTouch(index: slot, phase: touch.phase.rawValue, pad: touch.surface, finger: touch.finger,
                                            x: touch.x, y: touch.y, pressure: touch.pressure)
        diagnostics.touch(slot: slot, phase: touch.phase, result: result)
        return result
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery {
        output.controllerMotion(index: slot, sensor: sample.sensor, x: sample.x, y: sample.y, z: sample.z)
    }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery {
        output.controllerBattery(index: slot, state: state, percent: percent)
    }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery {
        output.steamControllerAttributes(index: slot, attributes)
    }
    func releaseHeldInput() -> ControllerDelivery {
        guard let transport else { return .failed }
        return releaseInputs(transport) ? .accepted : .blocked
    }
    func inputCleanupFailed() {
        guard let transport else { return }
        hub?.failInputCleanup(transport)
    }
}
