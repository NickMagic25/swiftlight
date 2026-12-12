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
    private var transport: StreamTransport?
    private var profile = MacControllerProfile.automatic
    #if os(macOS)
    @Published private(set) var steamAccessDenied = false
    @Published private(set) var lastSteamProfile: MacControllerProfile?
    private let steamLog = Logger(subsystem: "net.edrisil.swiftlight", category: "SteamController")
    private var reader: MacSteamControllerReader?
    private var claimingSteam = false
    private var captureID = UUID()
    private var steamSlots: [UInt64: SteamControllerSlot] = [:]
    private var announced: Set<Int> = []
    #endif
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

    init(controllerProvider: @escaping @MainActor () -> [GCController] = { GCController.controllers() },
         controllerSender: @escaping @MainActor (StreamTransport, UInt8, UInt16, ControllerInputState) -> Void = { transport, index, mask, input in
             transport.controller(index: index, activeMask: mask, buttons: input.buttons.rawValue,
                 leftTrigger: input.leftTrigger, rightTrigger: input.rightTrigger,
                 leftX: input.leftX, leftY: input.leftY, rightX: input.rightX, rightY: input.rightY)
         }) {
        self.controllerProvider = controllerProvider
        self.controllerSender = controllerSender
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
        guard self.transport !== transport else { return }
        retireCallbacks()
        #if os(macOS)
        stopMacInput()
        #endif
        self.transport?.releaseAllInputs()
        stopHaptics()
        self.profile = profile
        self.transport = transport
        observeControllers()
        refresh(resetAdmission: true)
        #if os(macOS)
        transportBecameReady(transport)
        #endif
    }
    #if os(macOS)
    func transportBecameReady(_ transport: StreamTransport) {
        if self.transport === transport, reader == nil, transport.controllerInputAvailable {
            // A window can acquire its input route before common-c finishes connecting.
            if controllers.keys.contains(where: { !announced.contains($0) }) { refresh(resetAdmission: false) }
            let id = captureID
            let reader = MacSteamControllerReader { [weak self] event in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.captureID == id else { return }
                    self.handleSteam(event)
                }
            }
            self.reader = reader
            reader.start()
        }
    }
    #endif
    /// Release stream input without discarding an independently owned menu route.
    func stop() {
        guard let transport else { return }
        retireCallbacks()
        #if os(macOS)
        stopMacInput()
        #endif
        transport.releaseAllInputs(); self.transport = nil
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
        #if os(macOS)
        for slot in steamSlots.values { mask |= UInt16(1) << slot.index }
        #endif
        return mask
    }
    private func refresh(resetAdmission: Bool) {
        let previous = controllers
        retireCallbacks()
        // Unsupported profiles do not occupy a host controller slot. Preserve
        // surviving player indices when another controller is connected/unplugged.
        let connected = controllerProvider()
        let available = connected.filter { controller in
            #if os(macOS)
            if claimingSteam || !steamSlots.isEmpty, Self.isSteam(controller) { return false }
            #endif
            return controller.extendedGamepad != nil
        }
        controllers = previous.filter { _, controller in available.contains { $0 === controller } }
        if resetAdmission { streamAdmission = [:]; navigation = [:] }
        for (index, controller) in previous where controllers[index] !== controller {
            #if os(macOS)
            announced.remove(index)
            #endif
            controller.playerIndex = .indexUnset
            streamAdmission[index] = nil; navigation[index] = nil
            try? players.removeValue(forKey: index)?.stop(atTime: CHHapticTimeImmediate)
            engines.removeValue(forKey: index)?.stop(completionHandler: nil)
            // Advertise the new mask even when the final device disappears and
            // there can no longer be a value-changed event from another device.
            send(.neutral, index: index)
        }
        for controller in available where !controllers.values.contains(where: { $0 === controller }) {
            guard let index = (0..<4).first(where: { activeMask & (1 << $0) == 0 }) else { break }
            controllers[index] = controller
        }
        #if os(macOS)
        if transport != nil {
            // GameController owns the system Home gesture even when raw HID supplies
            // the Steam controller's state. Its physical profile may have no extended pad.
            for controller in connected where Self.isSteam(controller) || controllers.values.contains(where: { $0 === controller }) {
                if let home = controller.physicalInputProfile.buttons[GCInputButtonHome] { claimSystemGesture(home) }
            }
        }
        #endif
        let callbackGeneration = generation
        for (index, controller) in controllers.sorted(by: { $0.key < $1.key }) {
            guard let pad = controller.extendedGamepad else { continue }
            controller.playerIndex = GCControllerPlayerIndex(rawValue: index) ?? .indexUnset
            handlerQueues[index] = controller.handlerQueue
            controller.handlerQueue = .main
            if transport != nil {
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
            #if os(macOS)
            if let transport, !announced.contains(index) {
                let buttons = Self.buttonMappings(pad).reduce(UInt32(0)) { bits, pair in
                    pair.0 == nil ? bits : bits | pair.1.rawValue
                }
                let type = profile.family(for: Self.family(controller)).rawValue
                if transport.controllerArrival(index: UInt8(index), activeMask: activeMask, type: type,
                    buttons: buttons, capabilities: (pad.leftTrigger.isAnalog || pad.rightTrigger.isAnalog ? 1 : 0) | (controller.haptics == nil ? 0 : 2)) {
                    announced.insert(index)
                }
            }
            #endif
            if transport != nil, var admission = streamAdmission[index] {
                send(admission.admit(current), index: index)
                streamAdmission[index] = admission
            }
        }
        scheduleRepeatIfNeeded()
    }

    private func receive(_ input: ControllerInputState, index: Int, generation callbackGeneration: UInt64) {
        guard callbackGeneration == generation, controllers[index] != nil else { return }
        if transport != nil, var admission = streamAdmission[index] {
            let accepted = admission.admit(input); streamAdmission[index] = admission
            send(accepted, index: index)
        } else if menuHandler != nil, var state = navigation[index] {
            let actions = state.consume(input, at: ProcessInfo.processInfo.systemUptime)
            navigation[index] = state
            deliver(actions, generation: callbackGeneration)
            scheduleRepeatIfNeeded()
        }
    }
    private func send(_ input: ControllerInputState, index: Int) {
        guard let transport else { return }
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

    #if os(macOS)
    private static func isSteam(_ controller: GCController) -> Bool {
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

    private func handleSteam(_ event: MacSteamControllerReader.Event) {
        guard let transport else { return }
        switch event {
        case .accessDenied:
            if !steamAccessDenied { steamAccessDenied = true }
        case .accessRestored:
            if steamAccessDenied { steamAccessDenied = false }
        case .input(let id, let report):
            if steamSlots[id] == nil {
                // Release any GameController view of the same Valve device before claiming its slot.
                if controllers.values.contains(where: { Self.isSteam($0) }) {
                    claimingSteam = true
                    refresh(resetAdmission: false)
                    claimingSteam = false
                }
                guard let index = (0..<4).first(where: { activeMask & (1 << $0) == 0 }) else { return }
                let slot = SteamControllerSlot(index: UInt8(index), profile: profile, initial: report)
                guard slot.announce(transport, mask: activeMask | (1 << index)) else { return }
                steamSlots[id] = slot
                let family = profile.family(for: .steam)
                lastSteamProfile = profile == .automatic ? .steam : profile
                steamLog.info("Native Steam Controller attached at player index \(index, privacy: .public), requested family \(family.rawValue, privacy: .public)")
            }
            steamSlots[id]?.update(report, transport: transport, mask: activeMask)
        case .removed(let id):
            guard let slot = steamSlots.removeValue(forKey: id) else { return }
            slot.release(transport, mask: activeMask)
            refresh(resetAdmission: false)
        }
    }

    private func stopMacInput() {
        captureID = UUID()
        reader?.stop()
        reader = nil
        if let transport {
            for id in Array(steamSlots.keys) {
                if let slot = steamSlots.removeValue(forKey: id) { slot.release(transport, mask: activeMask) }
            }
            var remaining = activeMask
            for index in announced.sorted() {
                remaining &= ~(1 << index)
                transport.controller(index: UInt8(index), activeMask: remaining, buttons: 0, leftTrigger: 0,
                    rightTrigger: 0, leftX: 0, leftY: 0, rightX: 0, rightY: 0)
            }
        }
        announced.removeAll()
    }
    #endif

    private func deliver(_ actions: [MenuControllerAction], generation callbackGeneration: UInt64) {
        for action in actions {
            guard generation == callbackGeneration, transport == nil, let menuHandler else { return }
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
        for (index, controller) in controllers {
            controller.extendedGamepad?.valueChangedHandler = nil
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
    private func stopHaptics() {
        for player in players.values { try? player.stop(atTime: CHHapticTimeImmediate) }; players = [:]
        for engine in engines.values { engine.stop(completionHandler: nil) }; engines = [:]
    }
    func rumble(index: Int, low: UInt16, high: UInt16) {
        #if os(macOS)
        if transport != nil, let id = steamSlots.first(where: { Int($0.value.index) == index })?.key {
            reader?.rumble(id: id, low: low, high: high)
            return
        }
        #endif
        guard transport != nil, let haptics = controllers[index]?.haptics else { return }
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
