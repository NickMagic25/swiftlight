import Foundation
import Combine
import OSLog
import GameController
import CoreHaptics
import SwiftlightCore
import SwiftlightTransport

/// Owns each controller's profile callbacks. Stream capture has exclusive
/// priority over local navigation; route generations retire queued callbacks.
@MainActor final class ControllerHub: ObservableObject {
    static let shared = ControllerHub()
    private let controllerProvider: @MainActor () -> [GCController]
    private let controllerSender: @MainActor (StreamTransport, UInt8, UInt16, ControllerInputState) -> Void
    private let rumbleDiagnostics: RumbleDiagnostics
    private var transport: StreamTransport?
    private var profile = MacControllerProfile.automatic
    @Published private(set) var steamAccessDenied = false
    @Published private(set) var lastSteamProfile: MacControllerProfile?
    private let steamLog = Logger(subsystem: "net.edrisil.swiftlight", category: "SteamController")
    private var reader: (any NativeSteamControllerSource)?
    /// Creates this platform's native source for one capture, or nil where none is available.
    private let nativeSourceFactory: @MainActor (RumbleDiagnostics, @escaping @Sendable (NativeSteamControllerEvent) -> Void)
        -> (any NativeSteamControllerSource)?
    private var claimingSteam = false
    /// Input admission is paused (focus loss); every controller stays attached to the stream.
    private(set) var paused = false
    /// Input admission epoch, advanced at every pause and resume. Native events carry the epoch
    /// current when the source published them; gameplay input and motion from another epoch
    /// are dropped, so nothing captured before a pause (or during it) reaches the game after a
    /// resume (QA RQ3, R2 F2). Lifecycle and metadata events are not epoch-bound.
    private let inputEpoch = InputEpoch()
    private var captureID = UUID()
    private var steamSlots: [UInt64: SteamControllerSlot] = [:]
    // Per-connection facts that can arrive before the slot is claimed.
    private var steamLinks: [UInt64: NativeSteamControllerLink] = [:]
    private var steamMetadata = SteamArrivalMetadata()
    private var announced: Set<Int> = []
    // Generic GameController sensors: host-requested rates, delivered gyro, sensors we activated.
    /// Internal for tests.
    var motionGates: [Int: MotionRateGate] = [:]
    /// Sensors this hub turned on, by the exact instance (R2-3).
    private var activatedMotion = ManualSensorOwnership<GCMotion>()
    private var lastBattery: [Int: SteamControllerBattery] = [:]
    private var batteryTask: Task<Void, Never>?
    private var controllers: [Int: GCController] = [:]
    private var observers: [NSObjectProtocol] = []
    private var engines: [Int: CHHapticEngine] = [:]
    private var players: [Int: CHHapticAdvancedPatternPlayer] = [:]
    private var handlerQueues: [Int: DispatchQueue] = [:]
    private var gesturePreferences: [ObjectIdentifier: (GCControllerElement, GCControllerElement.SystemGestureState)] = [:]
    private var streamAdmission: [Int: ControllerInputState.Admission] = [:]
    private var navigation: [Int: ControllerMenuInputState] = [:]
    private var menuOwner: UUID?
    private var menuHandler: (@MainActor (MenuControllerAction) -> Void)?
    private var repeatTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    /// Host-facing controller events for a transport (the transport itself outside tests).
    private let output: @MainActor (StreamTransport) -> any SteamControllerOutput
    private let inputAvailable: @MainActor (StreamTransport) -> Bool
    /// Releases the stream's input; false while the bridge still owes a rejected gyro zero.
    private let releaseInputs: @MainActor (StreamTransport) -> Bool

    init(controllerProvider: @escaping @MainActor () -> [GCController] = { GCController.controllers() },
         controllerSender: @escaping @MainActor (StreamTransport, UInt8, UInt16, ControllerInputState) -> Void = { transport, index, mask, input in
             transport.controller(index: index, activeMask: mask, buttons: input.buttons.rawValue,
                 leftTrigger: input.leftTrigger, rightTrigger: input.rightTrigger,
                 leftX: input.leftX, leftY: input.leftY, rightX: input.rightX, rightY: input.rightY)
         },
         rumbleDiagnostics: RumbleDiagnostics = .shared,
         nativeSourceFactory: @escaping @MainActor (RumbleDiagnostics, @escaping @Sendable (NativeSteamControllerEvent) -> Void)
            -> (any NativeSteamControllerSource)? = { ControllerHub.platformNativeSource(diagnostics: $0, publish: $1) },
         output: @escaping @MainActor (StreamTransport) -> any SteamControllerOutput = { $0 },
         inputAvailable: @escaping @MainActor (StreamTransport) -> Bool = { $0.controllerInputAvailable },
         releaseInputs: @escaping @MainActor (StreamTransport) -> Bool = { $0.releaseAllInputs() },
         pausedRetryDelays: [Double] = [0.05, 0.1, 0.2, 0.4, 0.8, 1, 1, 1, 1, 1]) {
        self.releaseInputs = releaseInputs
        self.pausedRetryDelays = pausedRetryDelays
        self.nativeSourceFactory = nativeSourceFactory
        self.output = output
        self.inputAvailable = inputAvailable
        self.controllerProvider = controllerProvider
        self.controllerSender = controllerSender
        self.rumbleDiagnostics = rumbleDiagnostics
    }

    func setMenuHandler(owner: UUID, handler: @escaping @MainActor (MenuControllerAction) -> Void) {
        let changedOwner = menuOwner != owner
        menuOwner = owner; menuHandler = handler
        observeControllers()
        if transport == nil { refresh(resetAdmission: changedOwner) }
    }
    func clearMenuHandler(owner: UUID) {
        guard menuOwner == owner else { return }
        menuOwner = nil; menuHandler = nil
        if transport == nil { deactivate() }
    }
    func start(transport: StreamTransport, profile: MacControllerProfile = .automatic) {
        guard self.transport !== transport else { resume(); return }
        paused = false
        retireCallbacks()
        stopNativeInput()
        if let old = self.transport {
            old.releaseAllInputs()
            if cleanupFailure?.transport === old { cleanupFailure = nil }
        }
        resetGenericStreamState()
        stopHaptics()
        self.profile = profile
        self.transport = transport
        observeControllers()
        refresh(resetAdmission: true)
        transportBecameReady(transport)
    }
    func transportBecameReady(_ transport: StreamTransport) {
        if self.transport === transport, reader == nil, inputAvailable(transport) {
            // A window can acquire its input route before common-c finishes connecting.
            if controllers.keys.contains(where: { !announced.contains($0) }) { refresh(resetAdmission: false) }
            let id = captureID
            let epoch = inputEpoch
            let reader = nativeSourceFactory(rumbleDiagnostics) { [weak self] event in
                let published = epoch.value
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.captureID == id else { return }
                    self.handleSteam(event, epoch: published)
                }
            }
            self.reader = reader
            reader?.start()
        }
    }

    static func platformNativeSource(diagnostics: RumbleDiagnostics,
                                     publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) -> (any NativeSteamControllerSource)? {
        #if os(macOS)
        MacSteamControllerReader(diagnostics: diagnostics, publish: publish)
        #elseif os(iOS)
        SteamControllerBluetooth.makeSource(publish: publish)
        #else
        nil
        #endif
    }
    /// Focus loss or an in-app input pause. The stream keeps every controller attached with its
    /// player index, family, capabilities, native-or-GameController ownership, metadata and
    /// host motion requests; only input admission stops. Held controls, touches and gyro are
    /// neutralized, and callbacks queued before the pause are retired. `start` with the same
    /// transport resumes; `stop` ends the stream's controllers.
    func pause() {
        guard let transport, !paused else { return }
        paused = true
        inputEpoch.advance()
        stopHaptics()
        for (id, slot) in steamSlots {
            slot.pause(output(transport), mask: activeMask)
            reader?.rumble(id: id, low: 0, high: 0)
            for stop in SteamHapticReport.stopAll { reader?.haptic(id: id, report: stop) }
        }
        for index in announced.sorted() where controllers[index] != nil {
            stopGenericGyro(index: index)
            send(.neutral, index: index, paused: true)
        }
        bridgeOwesZero = !releaseInputs(transport)
        // Reinstalls callbacks for the paused route (menu only) and gives gestures back.
        refresh(resetAdmission: false)
        if owesPausedNeutralization { schedulePausedRetry() }
    }

    /// Gyro zeros a pause owes because the input queue rejected them. Owned independently of
    /// the host's requested rates and the motion dedup caches (QA Q4).
    private var owesPausedNeutralization: Bool {
        bridgeOwesZero || !genericZeroOwed.isEmpty || steamSlots.values.contains { $0.owesGyroZero }
    }
    /// Per-stream: retired when the stream ends or another transport takes over (QA Q4).
    /// Internal for tests.
    var genericZeroOwed: Set<Int> = []
    private var bridgeOwesZero = false

    /// Retries owed pause neutralization (QA RQ5) without waiting for input, a resume or the end
    /// of the stream. Returns true while something is still owed.
    @discardableResult func retryPausedNeutralization() -> Bool {
        guard paused, let transport, owesPausedNeutralization else { return false }
        for slot in steamSlots.values where slot.owesGyroZero { slot.stopGyro(output: output(transport)) }
        for index in genericZeroOwed.sorted() { stopGenericGyro(index: index) }
        // Also retries the bridge's own retained zero.
        bridgeOwesZero = !releaseInputs(transport)
        return owesPausedNeutralization
    }

    private let pausedRetryDelays: [Double]
    private var pausedRetryTask: Task<Void, Never>?
    /// Bounded retry (about 6.5 s). If the zero is still owed after the last attempt, the host
    /// may keep integrating the last angular rate, so the stream fails instead of presenting a
    /// safe pause (lead decision on QA Q4). Resume, stop and a new stream retire it.
    private func schedulePausedRetry() {
        pausedRetryTask?.cancel()
        guard let transport else { return }
        let epoch = inputEpoch.value
        let delays = pausedRetryDelays
        pausedRetryTask = Task { @MainActor [weak self, weak transport] in
            for delay in delays {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, let transport, self.transport === transport,
                      self.paused, self.inputEpoch.value == epoch else { return }
                if !self.retryPausedNeutralization() { return }
            }
            guard !Task.isCancelled, let self, let transport, self.transport === transport,
                  self.paused, self.inputEpoch.value == epoch, self.owesPausedNeutralization else { return }
            self.failInputCleanup(transport)
        }
    }

    /// The coordinator's handler for a stream whose input could not be neutralized. Called at
    /// most once per transport.
    func onInputCleanupFailure(of transport: StreamTransport, _ handler: @escaping @MainActor () -> Void) {
        cleanupFailure = CleanupFailure(transport: transport, handler: handler)
    }
    /// Weak: a registration never keeps a stream's transport alive (R2 N2).
    private struct CleanupFailure {
        weak var transport: StreamTransport?
        let handler: @MainActor () -> Void
    }
    private var cleanupFailure: CleanupFailure?
    /// Shown when a stream ends because controller input could not be neutralized. The game
    /// keeps running on the host.
    static let inputCleanupFailureMessage = "The stream was ended because controller input could not be released. The game is still running on the host; reconnect to continue."
    private func failInputCleanup(_ transport: StreamTransport) {
        steamLog.error("Controller input could not be neutralized during a pause; ending the stream")
        guard let failure = cleanupFailure, failure.transport === transport else { return }
        cleanupFailure = nil
        failure.handler()
    }

    private func resume() {
        guard paused else { return }
        paused = false
        pausedRetryTask?.cancel(); pausedRetryTask = nil
        inputEpoch.advance()
        for slot in steamSlots.values { slot.resume() }
        // The source publishes each link's current report for this exact epoch, even if
        // unchanged, so the first new press after resume is not taken as held (R2 C1, QA Q2).
        // It also forgets its motion samples: the next one is sent even if unchanged, at the
        // host's requested rates (QA RQ4, R2 F4).
        reader?.resumeInput(epoch: inputEpoch.value)
        refresh(resetAdmission: true)
    }

    /// End of the stream: detach every controller and discard the stream's ownership state.
    /// An independently owned menu route stays.
    func stop() {
        guard let transport else { return }
        paused = false
        pausedRetryTask?.cancel(); pausedRetryTask = nil
        if cleanupFailure?.transport === transport { cleanupFailure = nil }
        retireCallbacks()
        stopNativeInput()
        // Terminal release; the bridge retires any zero still owed when the stream stops.
        transport.releaseAllInputs(); self.transport = nil
        resetGenericStreamState()
        stopHaptics()
        if menuHandler != nil { refresh(resetAdmission: true) }
        else { deactivate() }
    }

    private func observeControllers() {
        guard observers.isEmpty else { return }
        for name in [NSNotification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh(resetAdmission: false) }
            })
        }
    }

    private var activeMask: UInt16 {
        var mask = controllers.keys.reduce(UInt16(0)) { $0 | (UInt16(1) << $1) }
        for slot in steamSlots.values { mask |= UInt16(1) << slot.index }
        return mask
    }
    private func refresh(resetAdmission: Bool) {
        let previous = controllers
        retireCallbacks()
        // Unsupported profiles do not occupy a host controller slot. Preserve
        // surviving player indices when another controller is connected/unplugged.
        let connected = controllerProvider()
        let streaming = transport != nil && !paused
        let excluded = Self.nativelyOwned(connected, previous: previous, nativeLinks: steamSlots.count + (claimingSteam ? 1 : 0))
        let available = connected.filter { controller in
            controller.extendedGamepad != nil && !excluded.contains { $0 === controller }
        }
        controllers = previous.filter { _, controller in available.contains { $0 === controller } }
        if resetAdmission { streamAdmission = [:]; navigation = [:] }
        for (index, controller) in previous where controllers[index] !== controller {
            announced.remove(index)
            stopGenericGyro(index: index)
            // Restore exactly the sensors this route turned on for the controller leaving this
            // index (disconnect, replacement or native takeover), before the index is reused.
            activatedMotion.removeOwner(index: index)?.sensorsActive = false
            // The host drops this index's motion with the smaller mask below.
            motionGates[index] = nil; lastBattery[index] = nil; genericZeroOwed.remove(index)
            controller.playerIndex = .indexUnset
            streamAdmission[index] = nil; navigation[index] = nil
            try? players.removeValue(forKey: index)?.stop(atTime: CHHapticTimeImmediate)
            engines.removeValue(forKey: index)?.stop(completionHandler: nil)
            // Advertise the new mask even when the final device disappears and
            // there can no longer be a value-changed event from another device.
            // A removal is a lifecycle event: the host hears the smaller mask even while paused
            // (R2 F3, R1 N1).
            send(.neutral, index: index, paused: true)
        }
        for controller in available where !controllers.values.contains(where: { $0 === controller }) {
            guard let index = (0..<4).first(where: { activeMask & (1 << $0) == 0 }) else { break }
            controllers[index] = controller
        }
        if streaming {
            // GameController owns the system Home gesture even when raw HID supplies
            // the Steam controller's state. Its physical profile may have no extended pad.
            for controller in connected where Self.isSteam(controller) || controllers.values.contains(where: { $0 === controller }) {
                if let home = controller.physicalInputProfile.buttons[GCInputButtonHome] { claimSystemGesture(home) }
            }
        }
        let callbackGeneration = generation
        for (index, controller) in controllers.sorted(by: { $0.key < $1.key }) {
            guard let pad = controller.extendedGamepad else { continue }
            controller.playerIndex = GCControllerPlayerIndex(rawValue: index) ?? .indexUnset
            handlerQueues[index] = controller.handlerQueue
            controller.handlerQueue = .main
            if streaming {
                // Request direct events only for mapped stream controls. The
                // OS still arbitrates Home's Game Overlay gesture; iOS 26 can
                // deliver a double press to the app. Forward its delivered
                // edges without another timer and restore the preference later.
                for element in Self.gameplayElements(pad) { claimSystemGesture(element) }
            }
            let current = Self.sample(pad)
            if streamAdmission[index] == nil { streamAdmission[index] = .init(held: current) }
            if navigation[index] == nil { navigation[index] = .init(held: current) }
            pad.valueChangedHandler = { [weak self] pad, _ in
                // handlerQueue is explicitly main. Never retain a transport in
                // this callback: a retired callback cannot target a new stream.
                MainActor.assumeIsolated {
                    self?.receive(Self.sample(pad), index: index, generation: callbackGeneration)
                }
            }
            if let motion = Self.reportedMotion(controller) {
                motion.valueChangedHandler = { [weak self] motion in
                    MainActor.assumeIsolated { self?.receiveMotion(motion, index: index, generation: callbackGeneration) }
                }
            }
            if let transport, !announced.contains(index) {
                let buttons = Self.buttonMappings(pad).reduce(UInt32(0)) { bits, pair in
                    pair.0 == nil ? bits : bits | pair.1.rawValue
                }
                let type = profile.family(for: Self.family(controller)).rawValue
                if output(transport).controllerArrival(index: UInt8(index), activeMask: activeMask, type: type,
                    buttons: buttons, capabilities: Self.capabilities(controller, pad)) {
                    announced.insert(index)
                    sendBattery(index: index, force: true)
                }
            }
            if streaming, var admission = streamAdmission[index] {
                send(admission.admit(current), index: index)
                streamAdmission[index] = admission
            }
        }
        scheduleRepeatIfNeeded()
        scheduleBatteryPolling()
    }

    /// Every bit names a path this route implements for this physical controller.
    private static func capabilities(_ controller: GCController, _ pad: GCExtendedGamepad) -> UInt16 {
        var bits: UInt16 = pad.leftTrigger.isAnalog || pad.rightTrigger.isAnalog ? 0x01 : 0
        if controller.haptics != nil { bits |= 0x02 }
        // As SDL's Apple backend: both sensors only for a controller with a gyroscope.
        if reportedMotion(controller) != nil { bits |= 0x10 | 0x20 }
        if controller.battery != nil { bits |= 0x40 }
        return bits
    }
    private static func reportedMotion(_ controller: GCController) -> GCMotion? {
        guard let motion = controller.motion, motion.hasRotationRate else { return nil }
        return motion
    }

    private func receiveMotion(_ motion: GCMotion, index: Int, generation callbackGeneration: UInt64) {
        guard callbackGeneration == generation else { return }
        deliverGenericMotion([
            GameControllerSensors.accelerometer(x: motion.acceleration.x, y: motion.acceleration.y, z: motion.acceleration.z),
            GameControllerSensors.gyroscope(x: motion.rotationRate.x, y: motion.rotationRate.y, z: motion.rotationRate.z)],
            index: index, nowMs: UInt64(ProcessInfo.processInfo.systemUptime * 1000))
    }

    /// One GameController motion callback's samples, after the generation check. Internal for
    /// tests (a GCMotion cannot be constructed there).
    func deliverGenericMotion(_ samples: [MotionSample], index: Int, nowMs: UInt64) {
        guard !paused, let transport, announced.contains(index), var gate = motionGates[index] else { return }
        for sample in samples where gate.admit(sample, nowMs: nowMs) {
            let accepted = output(transport).controllerMotion(index: UInt8(index), sensor: sample.sensor, x: sample.x, y: sample.y, z: sample.z)
            // An accepted ordinary gyro zero settles an owed one (R2 N1).
            if Self.settlesGyroDebt(sample, accepted: accepted) { genericZeroOwed.remove(index) }
        }
        motionGates[index] = gate
    }

    private func genericMotionState(index: Int, sensor: MotionSensor, rateHz: UInt16) {
        guard transport != nil, announced.contains(index), let controller = controllers[index],
              let motion = Self.reportedMotion(controller) else { return }
        var gate = motionGates[index] ?? MotionRateGate()
        if sensor == .gyroscope, rateHz == 0 { stopGenericGyro(index: index) }
        gate.setRate(sensor, hz: rateHz)
        motionGates[index] = gate
        if motion.sensorsRequireManualActivation {
            if gate.isAnyActive, !motion.sensorsActive { motion.sensorsActive = true; activatedMotion.activated(motion, index: index) }
            if !gate.isAnyActive, activatedMotion.release(motion, index: index) { motion.sensorsActive = false }
        }
    }

    static func settlesGyroDebt(_ sample: MotionSample, accepted: Bool) -> Bool {
        accepted && sample.sensor == .gyroscope && sample.x == 0 && sample.y == 0 && sample.z == 0
    }

    /// A host integrating angular rate must not keep the last nonzero sample.
    private func stopGenericGyro(index: Int) {
        guard let transport, genericZeroOwed.contains(index) || motionGates[index]?.deliveredMotion == true else { return }
        // A rejected zero stays owed in `genericZeroOwed`, whatever later rate changes do to the gate.
        if output(transport).controllerMotion(index: UInt8(index), sensor: .gyroscope, x: 0, y: 0, z: 0) {
            genericZeroOwed.remove(index)
            motionGates[index]?.resetSamples()
        } else {
            genericZeroOwed.insert(index)
        }
    }

    private func sendBattery(index: Int, force: Bool) {
        guard let transport, announced.contains(index), let battery = controllers[index]?.battery else { return }
        let value = GameControllerSensors.battery(level: battery.batteryLevel, stateRawValue: battery.batteryState.rawValue)
        guard force || lastBattery[index] != value else { return }
        if output(transport).controllerBattery(index: UInt8(index), state: value.state, percent: value.percent) { lastBattery[index] = value }
    }

    /// GCDeviceBattery has no change callback; poll at a low rate while streaming.
    private func scheduleBatteryPolling() {
        guard transport != nil, controllers.values.contains(where: { $0.battery != nil }) else {
            batteryTask?.cancel(); batteryTask = nil; return
        }
        guard batteryTask == nil else { return }
        batteryTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, self.transport != nil else { return }
                for index in self.controllers.keys.sorted() { self.sendBattery(index: index, force: false) }
            }
        }
    }

    private func receive(_ input: ControllerInputState, index: Int, generation callbackGeneration: UInt64) {
        guard callbackGeneration == generation, controllers[index] != nil else { return }
        if transport != nil, !paused, var admission = streamAdmission[index] {
            let accepted = admission.admit(input); streamAdmission[index] = admission
            send(accepted, index: index)
        } else if transport == nil || paused, menuHandler != nil, var state = navigation[index] {
            let actions = state.consume(input, at: ProcessInfo.processInfo.systemUptime)
            navigation[index] = state
            deliver(actions, generation: callbackGeneration)
            scheduleRepeatIfNeeded()
        }
    }
    private func send(_ input: ControllerInputState, index: Int, paused allowPaused: Bool = false) {
        guard let transport, !paused || allowPaused else { return }
        controllerSender(transport, UInt8(index), activeMask, input)
    }
    private static func buttonMappings(_ pad: GCExtendedGamepad) -> [(GCControllerButtonInput?, ControllerButtons)] {
        [
            (pad.buttonA, .a), (pad.buttonB, .b), (pad.buttonX, .x), (pad.buttonY, .y),
            (pad.dpad.up, .up), (pad.dpad.down, .down), (pad.dpad.left, .left), (pad.dpad.right, .right),
            (pad.leftShoulder, .leftShoulder), (pad.rightShoulder, .rightShoulder),
            (pad.buttonMenu, .menu), (pad.buttonOptions, .options), (pad.buttonHome, .guide),
            (pad.leftThumbstickButton, .leftStick), (pad.rightThumbstickButton, .rightStick)]
    }
    private static func gameplayElements(_ pad: GCExtendedGamepad) -> [GCControllerElement] {
        var elements: [GCControllerElement] = buttonMappings(pad).compactMap { $0.0 }
        elements += [pad.leftTrigger, pad.rightTrigger,
            pad.dpad, pad.dpad.xAxis, pad.dpad.yAxis,
            pad.leftThumbstick, pad.leftThumbstick.xAxis, pad.leftThumbstick.yAxis,
            pad.rightThumbstick, pad.rightThumbstick.xAxis, pad.rightThumbstick.yAxis]
        return elements
    }
    private static func sample(_ pad: GCExtendedGamepad) -> ControllerInputState {
        var buttons: ControllerButtons = []
        for (button, flag) in buttonMappings(pad) where button?.isPressed == true { buttons.insert(flag) }
        return ControllerInputState(buttons: buttons, leftTrigger: pad.leftTrigger.value, rightTrigger: pad.rightTrigger.value,
            leftX: pad.leftThumbstick.xAxis.value, leftY: pad.leftThumbstick.yAxis.value,
            rightX: pad.rightThumbstick.xAxis.value, rightY: pad.rightThumbstick.yAxis.value)
    }

    static func isSteam(_ controller: GCController) -> Bool {
        [controller.productCategory, controller.vendorName ?? ""].contains {
            $0.localizedCaseInsensitiveContains("Steam Controller")
        }
    }

    private static func family(_ controller: GCController) -> ControllerFamily {
        if Self.isSteam(controller) { return .steam }
        switch controller.productCategory {
        case GCProductCategoryXboxOne: return .xbox
        case GCProductCategoryDualSense, GCProductCategoryDualShock4: return .playStation
        default:
            let name = controller.vendorName ?? controller.productCategory
            return name.localizedCaseInsensitiveContains("Nintendo") || name.localizedCaseInsensitiveContains("Switch Pro") ? .nintendo : .unknown
        }
    }

    /// The GameController views to leave out because a native link owns that physical controller.
    /// GameController exposes no serial to tie a view to its native link, so one view is excluded per
    /// native link, never every Steam device: a second controller seen only by GameController keeps
    /// playing. Admitted views go first (in player order), since a claimed controller was usually
    /// already playing through GameController. Matching identities beyond this needs device evidence.
    static func nativelyOwned(_ connected: [GCController], previous: [Int: GCController], nativeLinks: Int) -> [GCController] {
        guard nativeLinks > 0 else { return [] }
        let steam = connected.filter { isSteam($0) && $0.extendedGamepad != nil }
        let admitted = previous.sorted { $0.key < $1.key }.map(\.value).filter { view in steam.contains { $0 === view } }
        let others = steam.filter { view in !admitted.contains { $0 === view } }
        return Array((admitted + others).prefix(nativeLinks))
    }

    private func handleSteam(_ event: NativeSteamControllerEvent, epoch: UInt64? = nil) {
        guard let transport else { return }
        let current = epoch.map { $0 == inputEpoch.value } ?? true
        switch event {
        case .accessDenied:
            if !steamAccessDenied { steamAccessDenied = true }
        case .accessRestored:
            if steamAccessDenied { steamAccessDenied = false }
        case .connected(let id, let link):
            steamLinks[id] = link
        case .attributes(let id, let value):
            if let slot = steamSlots[id] { slot.attributes(value, output: output(transport)) } else { steamMetadata.attributes[id] = value }
        case .battery(let id, let value):
            if let slot = steamSlots[id] { slot.battery(value, output: output(transport)) } else { steamMetadata.batteries[id] = value }
        case .motion(let id, let samples):
            guard current else { return }
            steamSlots[id]?.motion(samples, output: output(transport))
        case .baseline(let id, let report, let requested):
            // Only the baseline this admission asked for, for a link that is still connected.
            guard requested == inputEpoch.value, !paused, steamLinks[id] != nil else { return }
            if let slot = steamSlots[id] { slot.baseline(report) }
            else { attachSteam(id, report, transport: transport, current: true) }
        case .input(let id, let report):
            if steamSlots[id] == nil {
                attachSteam(id, report, transport: transport, current: current)
            } else if current {
                // Reports published before the latest pause or resume are not gameplay input.
                steamSlots[id]?.update(report, transport: output(transport), mask: activeMask)
            }
        case .removed(let id):
            steamLinks[id] = nil; steamMetadata.remove(id)
            guard let slot = steamSlots.removeValue(forKey: id) else { return }
            slot.release(output(transport), mask: activeMask)
            refresh(resetAdmission: false)
        }
    }

    /// Attaches a native controller from its first report. A report from an earlier admission
    /// epoch still attaches it (presence is lifecycle), but none of its controls count: the
    /// slot waits for the current baseline (QA Q3).
    private func attachSteam(_ id: UInt64, _ report: SteamControllerReport, transport: StreamTransport, current: Bool) {
        // Release any GameController view of the same Valve device before claiming its slot.
        if controllers.values.contains(where: { Self.isSteam($0) }) {
            claimingSteam = true
            refresh(resetAdmission: false)
            claimingSteam = false
        }
        guard let index = (0..<4).first(where: { activeMask & (1 << $0) == 0 }) else { return }
        let slot = SteamControllerSlot(index: UInt8(index), profile: profile, initial: report,
                                       transport: steamLinks[id]?.transport ?? .usb,
                                       reportsBattery: steamLinks[id]?.reportsBattery ?? true)
        guard steamMetadata.announce(slot, id: id, output: output(transport), mask: activeMask | (1 << index)) else { return }
        // Attached during a pause: it waits, like the others, for input to resume.
        if paused { slot.pause(output(transport), mask: activeMask | (1 << index)) }
        else if !current {
            slot.requireBaseline()
            reader?.resumeInput(epoch: inputEpoch.value)
        }
        steamSlots[id] = slot
        let family = profile.family(for: .steam)
        lastSteamProfile = profile == .automatic ? .steam : profile
        steamLog.info("Native Steam Controller attached at player index \(index, privacy: .public), requested family \(family.rawValue, privacy: .public)")
        if current { slot.update(report, transport: output(transport), mask: activeMask) }
    }

    private func stopNativeInput() {
        captureID = UUID()
        reader?.stop()
        reader = nil
        steamLinks = [:]; steamMetadata = SteamArrivalMetadata()
        if let transport {
            for id in Array(steamSlots.keys) {
                if let slot = steamSlots.removeValue(forKey: id) { slot.release(output(transport), mask: activeMask) }
            }
            var remaining = activeMask
            for index in announced.sorted() {
                stopGenericGyro(index: index)
                remaining &= ~(1 << index)
                output(transport).controller(index: UInt8(index), activeMask: remaining, buttons: 0, leftTrigger: 0,
                    rightTrigger: 0, leftX: 0, leftY: 0, rightX: 0, rightY: 0)
            }
        }
        announced.removeAll()
    }

    private func deliver(_ actions: [MenuControllerAction], generation callbackGeneration: UInt64) {
        for action in actions {
            guard generation == callbackGeneration, transport == nil || paused, let menuHandler else { return }
            menuHandler(action)
        }
    }
    private func scheduleRepeatIfNeeded() {
        guard transport == nil, menuHandler != nil, navigation.values.contains(where: \.isRepeating) else {
            repeatTask?.cancel(); repeatTask = nil; return
        }
        guard repeatTask == nil else { return }
        let callbackGeneration = generation
        repeatTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                guard let self, self.generation == callbackGeneration, self.transport == nil else { return }
                let now = ProcessInfo.processInfo.systemUptime
                for index in self.navigation.keys.sorted() {
                    guard var state = self.navigation[index] else { continue }
                    let action = state.repeatAction(at: now)
                    self.navigation[index] = state
                    if let action { self.deliver([action], generation: callbackGeneration) }
                    guard self.generation == callbackGeneration else { return }
                }
                if !self.navigation.values.contains(where: \.isRepeating) {
                    self.repeatTask = nil; return
                }
            }
        }
    }

    private func claimSystemGesture(_ element: GCControllerElement) {
        let id = ObjectIdentifier(element)
        guard gesturePreferences[id] == nil else { return }
        gesturePreferences[id] = (element, element.preferredSystemGestureState)
        element.preferredSystemGestureState = .disabled
    }

    private func retireCallbacks() {
        generation &+= 1
        repeatTask?.cancel(); repeatTask = nil
        batteryTask?.cancel(); batteryTask = nil
        for (index, controller) in controllers {
            controller.extendedGamepad?.valueChangedHandler = nil
            controller.motion?.valueChangedHandler = nil
            if let queue = handlerQueues[index] { controller.handlerQueue = queue }
        }
        handlerQueues = [:]
        for (element, preference) in gesturePreferences.values { element.preferredSystemGestureState = preference }
        gesturePreferences.removeAll()
    }
    private func deactivate() {
        retireCallbacks()
        for controller in controllers.values { controller.playerIndex = .indexUnset }
        controllers = [:]; streamAdmission = [:]; navigation = [:]
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers = []
        stopHaptics()
    }
    /// Per-stream arrival, sensor and battery state. The bridge's input release already
    /// zeroed any moving gyro; sensors this route activated are turned back off.
    private func resetGenericStreamState() {
        // The previous stream's cleanup obligations end with it; they never fail a later one.
        pausedRetryTask?.cancel(); pausedRetryTask = nil
        genericZeroOwed = []; bridgeOwesZero = false
        announced.removeAll()
        for motion in activatedMotion.releaseAll() { motion.sensorsActive = false }
        motionGates = [:]; lastBattery = [:]
        batteryTask?.cancel(); batteryTask = nil
    }

    private func stopHaptics() {
        for player in players.values { try? player.stop(atTime: CHHapticTimeImmediate) }; players = [:]
        for engine in engines.values { engine.stop(completionHandler: nil) }; engines = [:]
    }
    /// The host's sensor rate request (0x5501) for a player index; zero stops it.
    func motionState(index: Int, sensor: MotionSensor, rateHz: UInt16) {
        if let transport, let (id, slot) = steamSlots.first(where: { Int($0.value.index) == index }) {
            slot.motionRate(sensor, hz: rateHz, output: output(transport))
            reader?.setMotionRate(id: id, sensor: sensor, hz: rateHz)
            return
        }
        genericMotionState(index: index, sensor: sensor, rateHz: rateHz)
    }

    /// Vibepollo native Steam haptic report for a player index (only sent when advertised).
    func steamHaptic(index: Int, report: [UInt8]) {
        if transport != nil, !paused, let id = steamSlots.first(where: { Int($0.value.index) == index })?.key {
            reader?.haptic(id: id, report: report)
        }
    }

    /// Vibepollo settings write for a player index (only sent to Bluetooth LE links that advertised it).
    func steamSettings(index: Int, command: UInt8, triples: [UInt8]) {
        if transport != nil, let id = steamSlots.first(where: { Int($0.value.index) == index })?.key {
            reader?.hostSettings(id: id, command: command, triples: triples)
        }
    }

    func rumble(index: Int, low: UInt16, high: UInt16) {
        // No new feedback while the stream's input is paused; effects already stopped at pause.
        if paused, low != 0 || high != 0 {
            rumbleDiagnostics.received(index: index, low: low, high: high, route: .noOutput)
            return
        }
        if transport != nil, let id = steamSlots.first(where: { Int($0.value.index) == index })?.key {
            rumbleDiagnostics.received(index: index, low: low, high: high, route: .steamHID(connection: id))
            reader?.rumble(id: id, low: low, high: high)
            return
        }
        guard transport != nil, let haptics = controllers[index]?.haptics else {
            rumbleDiagnostics.received(index: index, low: low, high: high, route: transport == nil ? .noStream : .noOutput)
            return
        }
        rumbleDiagnostics.received(index: index, low: low, high: high, route: .gameController)
        do {
            try players[index]?.stop(atTime: CHHapticTimeImmediate)
            guard low != 0 || high != 0 else { return }
            let engine = engines[index] ?? haptics.createEngine(withLocality: .default)
            guard let engine else { return }; engines[index] = engine; try engine.start()
            let intensity = Float(max(low, high)) / Float(UInt16.max)
            let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: Float(high) / Float(UInt16.max))], relativeTime: 0, duration: 1)
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            let player = try engine.makeAdvancedPlayer(with: pattern); player.loopEnabled = true; players[index] = player; try player.start(atTime: CHHapticTimeImmediate)
        } catch { /* Optional controller haptics can disappear on hot unplug. Input remains active. */ }
    }
}

/// The hub's input admission epoch, readable from a native source's queue.
final class InputEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0
    var value: UInt64 { lock.withLock { current } }
    func advance() { lock.withLock { current &+= 1 } }
}
