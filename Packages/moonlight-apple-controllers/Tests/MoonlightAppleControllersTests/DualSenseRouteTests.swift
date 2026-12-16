import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// DualSense on the GameController route: touchpad click and contacts, light and adaptive
/// triggers, through the real manager and public session. The views subclass the framework's
/// own `GCDualSenseGamepad`, whose real elements tests set directly; the light and
/// triggers are recorded through the manager's output seams (the framework cannot construct
/// them). Nothing here shows what any OS reports for a physical controller.
@Suite(.serialized) @MainActor struct DualSenseRouteTests {
    static let touchpadClick: UInt32 = 0x100000

    /// A finger down or moving on touch surface `finger` at (x, y), as GameController reports it.
    private func touch(_ view: DualSenseView, finger: Int, _ x: Float, _ y: Float) {
        let surface = view.pad.surfaces[finger]
        surface.state = surface.state == .up ? .down : .moving
        surface.position.setValueForXAxis(x, yAxis: y)
        view.pad.valueChangedHandler?(view.pad, surface)
    }

    /// The finger lifts; the surface keeps its last position, as Apple documents.
    private func lift(_ view: DualSenseView, finger: Int) {
        let surface = view.pad.surfaces[finger]
        surface.state = .up
        view.pad.valueChangedHandler?(view.pad, surface)
    }

    private func press(_ view: DualSenseView, _ value: Float) {
        let pad = view.pad, callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; pad.touchpadButton.setValue(value); pad.valueChangedHandler = callback
        callback?(pad, pad.touchpadButton)
    }

    private func manager(_ connected: @escaping @MainActor () -> [GCController], lab: OutputRecorder) -> ControllerManager {
        let manager = ControllerManager(controllerProvider: connected, neutralizationRetryDelays: [5])
        manager.lightOutputs = { lab.light(for: $0) }
        manager.triggerOutputs = { lab.triggers(for: $0) }
        return manager
    }

    // MARK: Arrival

    @Test func aDualSenseArrivesWithItsTouchpadLightAndAdaptiveTriggers() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [view], triggered: [view])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        let arrival = try #require(sink.arrivals.first)
        #expect(arrival.device.kind == .dualSense)
        #expect(arrival.device.features.isSuperset(of: [.touchSurface, .light, .adaptiveTriggers]))
        #expect(!arrival.device.features.contains(.touchpads), "one surface, not two pads")
        #expect(arrival.device.buttons.rawValue & Self.touchpadClick == Self.touchpadClick)
        #expect(arrival.presentation.touch == .separatePads)
        session.end()
    }

    @Test func aControllerWithoutThemArrivesWithoutLightOrAdaptiveTriggers() throws {
        let view = XboxView(share: false), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        let features = try #require(sink.arrivals.first).device.features
        #expect(features.isDisjoint(with: [.touchSurface, .light, .adaptiveTriggers]))
        #expect(session.feedback(slot: 0, .light(red: 1, green: 2, blue: 3)) == .unsupported)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: .off, right: nil)) == .unsupported)
        session.end()
    }

    // MARK: Touchpad

    @Test func theTouchpadClickReachesTheHostAsTheTouchpadButton() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        press(view, 1)
        #expect(sink.frames.last?.state.buttons.rawValue == Self.touchpadClick)
        press(view, 0)
        #expect(sink.frames.last?.state.buttons.rawValue == 0)
        session.end()
    }

    @Test func twoContactsBeginMoveAndEndOnSurfaceZero() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        touch(view, finger: 0, -0.5, 0.5)
        touch(view, finger: 1, 0.5, -0.5)
        touch(view, finger: 0, -0.5, 0)
        lift(view, finger: 0)
        lift(view, finger: 1)
        #expect(sink.touches.map(\.touch) == [
            ControllerTouch(phase: .began, surface: 0, finger: 0, x: 0.25, y: 0.25, pressure: 1),
            ControllerTouch(phase: .began, surface: 0, finger: 1, x: 0.75, y: 0.75, pressure: 1),
            ControllerTouch(phase: .moved, surface: 0, finger: 0, x: 0.25, y: 0.5, pressure: 1),
            ControllerTouch(phase: .ended, surface: 0, finger: 0, x: 0, y: 0, pressure: 0),
            ControllerTouch(phase: .ended, surface: 0, finger: 1, x: 0, y: 0, pressure: 0)])
        #expect(sink.touches.allSatisfy { $0.slot == 0 })
        session.end()
    }

    @Test func aContactAtTheCentreIsAContactAndALiftEndsItWhereverItWas() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        touch(view, finger: 0, 0, 0)
        lift(view, finger: 0)
        #expect(sink.touches.map(\.touch) == [
            ControllerTouch(phase: .began, surface: 0, finger: 0, x: 0.5, y: 0.5, pressure: 1),
            ControllerTouch(phase: .ended, surface: 0, finger: 0, x: 0, y: 0, pressure: 0)])
        session.end()
    }

    /// The framework's DualSense class lists its touchpad only as two location pads, whose
    /// values Apple documents as saying nothing about contact: such a profile offers no touch.
    @Test func locationPadsAloneMakeNoContactsAndNoTouchSurface() throws {
        let view = DualSenseView(touchSurfaces: false), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        let arrival = try #require(sink.arrivals.first)
        #expect(!arrival.device.features.contains(.touchSurface))
        #expect(arrival.presentation.touch == .none)
        #expect(arrival.device.buttons.rawValue & Self.touchpadClick == Self.touchpadClick, "the click is still a button")
        view.pad.touchpadPrimary.setValueForXAxis(0.5, yAxis: 0.5)
        view.pad.valueChangedHandler?(view.pad, view.pad.touchpadPrimary)
        #expect(sink.touches.isEmpty)
        session.end()
    }

    @Test func aContactHeldWhenTheControllerArrivesIsFilteredUntilItLifts() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        view.pad.surfaces[0].state = .down; view.pad.surfaces[0].position.setValueForXAxis(0.5, yAxis: 0.5)
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        touch(view, finger: 0, 0.25, 0.5)
        #expect(sink.touches.isEmpty, "the selecting touch does not reach the game")
        lift(view, finger: 0)
        touch(view, finger: 0, 0.5, 0.5)
        #expect(sink.touches.map(\.touch.phase) == [.began])
        session.end()
    }

    @Test func pauseEndsEveryContactAndResumeFiltersOnesStillHeld() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        touch(view, finger: 0, 0.5, 0.5)
        touch(view, finger: 1, -0.5, -0.5)
        session.pause()
        #expect(sink.touches.suffix(2).map(\.touch) == [
            ControllerTouch(phase: .ended, surface: 0, finger: 0, x: 0, y: 0, pressure: 0),
            ControllerTouch(phase: .ended, surface: 0, finger: 1, x: 0, y: 0, pressure: 0)])
        let count = sink.touches.count
        touch(view, finger: 0, 0.25, 0.25)
        #expect(sink.touches.count == count, "nothing while paused")
        session.resume()
        touch(view, finger: 0, 0.3, 0.3)
        #expect(sink.touches.count == count, "a contact held across the pause stays filtered until it lifts")
        lift(view, finger: 1)
        lift(view, finger: 0)
        touch(view, finger: 0, 0.1, 0.1)
        #expect(sink.touches.suffix(1).map(\.touch.phase) == [.began])
        session.end()
    }

    @Test func aRefusedContactEndStaysOwedUntilTheSinkTakesIt() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let manager = manager({ [view] }, lab: lab)
        let session = manager.begin(sink: sink)
        touch(view, finger: 0, 0.5, 0.5)
        sink.touchResult = .blocked
        lift(view, finger: 0)
        #expect(manager.touchOwed == [0])
        #expect(manager.owesNeutralization)
        sink.touchResult = .accepted
        manager.retryNeutralization()
        #expect(manager.touchOwed.isEmpty)
        #expect(sink.touches.map(\.touch.phase) == [.began, .ended])
        session.end()
    }

    @Test func aDepartingControllersContactEndsBeforeItsRemoval() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        var connected: [GCController] = [view]
        let sink = RecordingSink()
        let session = manager({ connected }, lab: lab).begin(sink: sink)
        touch(view, finger: 1, 0.5, 0.5)
        var touchesAtRemoval: Int?
        sink.onEachState = { [unowned sink] frame in
            if frame.slots & 1 == 0, touchesAtRemoval == nil { touchesAtRemoval = sink.touches.count }
        }
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(sink.touches.last?.touch == ControllerTouch(phase: .ended, surface: 0, finger: 1, x: 0, y: 0, pressure: 0))
        #expect(touchesAtRemoval == 2, "the contact ends before the state with the smaller mask")
        session.end()
    }

    @Test func theSessionsFinalReleasesEndHeldContacts() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [])
        let sink = RecordingSink()
        let session = manager({ [view] }, lab: lab).begin(sink: sink)
        touch(view, finger: 0, 0.5, 0.5)
        session.end()
        #expect(sink.touches.last?.touch == ControllerTouch(phase: .ended, surface: 0, finger: 0, x: 0, y: 0, pressure: 0))
    }

    // MARK: Light

    @Test func theLightTakesTheHostsColorAndGetsItsOwnBackAtTheEnd() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [view], triggered: [])
        lab.lights[0].rgb = [0, 0, 1]
        let session = manager({ [view] }, lab: lab).begin(sink: RecordingSink())
        #expect(session.feedback(slot: 0, .light(red: 255, green: 51, blue: 0)) == .accepted(.gameController))
        #expect(lab.lights[0].rgb == [1, 0.2, 0])
        session.pause()
        #expect(session.feedback(slot: 0, .light(red: 0, green: 255, blue: 0)) == .accepted(.gameController),
                "a color is a setting, not an effect")
        #expect(lab.lights[0].rgb == [0, 1, 0])
        session.end()
        #expect(lab.lights[0].rgb == [0, 0, 1], "the controller's own color")
    }

    @Test func theLightGetsItsOwnColorBackWhenTheSessionEndsIntoLocalInput() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [view], triggered: [])
        lab.lights[0].rgb = [0, 0, 1]
        let manager = manager({ [view] }, lab: lab)
        manager.setLocalInputHandler { _, _ in }
        let session = manager.begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .light(red: 255, green: 0, blue: 0))
        session.end()
        #expect(lab.lights[0].rgb == [0, 0, 1], "the controller stays in use for menus, in its own color")
        manager.setLocalInputHandler(nil)
    }

    @Test func aDepartingControllersLightGetsItsOwnColorBack() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [view], triggered: [])
        lab.lights[0].rgb = [0.5, 0.5, 0.5]
        var connected: [GCController] = [view]
        let session = manager({ connected }, lab: lab).begin(sink: RecordingSink())
        let attachment = try #require(session.attachment(slot: 0))
        _ = session.feedback(slot: 0, .light(red: 255, green: 0, blue: 0))
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(lab.lights[0].rgb == [0.5, 0.5, 0.5])
        #expect(session.feedback(to: attachment, .light(red: 1, green: 1, blue: 1)) == .detached)
        session.end()
    }

    // MARK: Adaptive triggers

    static let feedback = AdaptiveTriggerEffect.feedback(strengths: [0, 0, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5])
    static let weapon = AdaptiveTriggerEffect.weapon(start: 0.2, end: 0.6, strength: 1)

    @Test func eachTriggerGetsItsOwnEffectAndNilLeavesATriggerAsItIs() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [view])
        let session = manager({ [view] }, lab: lab).begin(sink: RecordingSink())
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: Self.feedback, right: Self.weapon)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: nil, right: .off)) == .accepted(.gameController))
        #expect(lab.triggerLog == ["0 left \(Self.feedback)", "0 right \(Self.weapon)", "0 right off"])
        session.end()
    }

    /// A host simple-feedback block (the tester's Stiff) reaches both triggers as feedback, and
    /// a simple-weapon block (its Click) as off, with nothing left of the earlier effect.
    @Test func decodedSimpleBlocksReachTheTriggers() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [view])
        let session = manager({ [view] }, lab: lab).begin(sink: RecordingSink())
        func decoded(_ type: UInt8, _ bytes: [UInt8]) -> AdaptiveTriggerEffect? {
            guard case .effect(let effect) = AdaptiveTriggerEffect.dualSense(type: type, payload: bytes + [UInt8](repeating: 0, count: 10 - bytes.count))
            else { return nil }
            return effect
        }
        let stiff = try #require(decoded(0x01, [0x00, 0xFF]))
        #expect(decoded(0x02, [0x50, 0xA0, 0x00]) == nil)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: stiff, right: stiff)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: .off, right: .off)) == .accepted(.gameController))
        let full = AdaptiveTriggerEffect.feedback(strengths: [Float](repeating: 1, count: 10))
        #expect(lab.triggerLog == ["0 left \(full)", "0 right \(full)", "0 left off", "0 right off"])
        session.end()
    }

    @Test func effectsStopAtPauseWaitWhilePausedAndOffStillApplies() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [view])
        let session = manager({ [view] }, lab: lab).begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .adaptiveTriggers(left: Self.weapon, right: nil))
        session.pause()
        #expect(lab.triggerLog.suffix(2) == ["0 left off", "0 right off"], "resistance does not outlast focus")
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: Self.weapon, right: nil)) == .paused)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: .off, right: .off)) == .accepted(.gameController))
        #expect(lab.triggerLog.count == 5)
        session.resume()
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: nil, right: Self.feedback)) == .accepted(.gameController))
        session.end()
        #expect(lab.triggerLog.suffix(2) == ["0 left off", "0 right off"], "and not the session")
    }

    @Test func aDepartingControllersTriggersAreTurnedOffAndItsAttachmentIsDetached() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [view])
        var connected: [GCController] = [view]
        let session = manager({ connected }, lab: lab).begin(sink: RecordingSink())
        let attachment = try #require(session.attachment(slot: 0))
        _ = session.feedback(to: attachment, .adaptiveTriggers(left: nil, right: Self.weapon))
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(lab.triggerLog.suffix(2) == ["0 left off", "0 right off"])
        #expect(session.feedback(to: attachment, .adaptiveTriggers(left: Self.weapon, right: nil)) == .detached)
        session.end()
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: .off, right: nil)) == .ended)
    }

    @Test func malformedEffectsAreInvalidAndNothingIsApplied() throws {
        let view = DualSenseView(), lab = OutputRecorder(lit: [], triggered: [view])
        let session = manager({ [view] }, lab: lab).begin(sink: RecordingSink())
        for effect: AdaptiveTriggerEffect in [.feedback(strengths: [1, 1]), .weapon(start: 0.6, end: 0.2, strength: 1),
                                              .vibration(amplitudes: Array(repeating: 2, count: 10), frequency: 0.5),
                                              .weapon(start: .nan, end: 1, strength: 1)] {
            #expect(session.feedback(slot: 0, .adaptiveTriggers(left: .off, right: effect)) == .invalid)
        }
        #expect(lab.triggerLog.isEmpty, "the valid left half of an invalid request is not applied either")
        session.end()
    }

    // MARK: Mixed controllers

    @Test func withAnXboxControllerBesideItOnlyTheDualSenseTouchesAndLights() throws {
        let xbox = XboxView(share: false), dualSense = DualSenseView()
        let lab = OutputRecorder(lit: [dualSense], triggered: [dualSense])
        let sink = RecordingSink()
        let session = manager({ [xbox, dualSense] }, lab: lab).begin(sink: sink)
        let slot = try #require(sink.arrivals.first { $0.device.kind == .dualSense }).slot
        touch(dualSense, finger: 0, 0.5, 0.5)
        #expect(sink.touches.map(\.slot) == [slot])
        let xboxSlot = Int(1 - slot)
        #expect(session.feedback(slot: xboxSlot, .light(red: 1, green: 1, blue: 1)) == .unsupported)
        #expect(session.feedback(slot: xboxSlot, .adaptiveTriggers(left: Self.weapon, right: nil)) == .unsupported)
        #expect(session.feedback(slot: Int(slot), .adaptiveTriggers(left: Self.weapon, right: nil)) == .accepted(.gameController))
        #expect(lab.triggerLog == ["0 left \(Self.weapon)"], "the DualSense's own trigger")
        session.end()
    }
}

/// A GameController view of a DualSense with the framework's own DualSense profile.
@MainActor final class DualSenseView: GCController {
    let pad: FakeDualSensePad
    init(touchSurfaces: Bool = true) { pad = FakeDualSensePad(touchSurfaces: touchSurfaces); super.init() }
    override var extendedGamepad: GCExtendedGamepad? { pad }
    override var productCategory: String { GCProductCategoryDualSense }
    override var vendorName: String? { "DualSense Wireless Controller" }
}

/// One touch surface with explicit contact state, positioned through a real direction pad.
final class FakeTouchSurface: GCControllerTouchpad {
    var state: GCControllerTouchpad.TouchState = .up
    let position: GCControllerDirectionPad
    init(_ position: GCControllerDirectionPad) { self.position = position; super.init() }
    override var touchState: GCControllerTouchpad.TouchState { state }
    override var touchSurface: GCControllerDirectionPad { position }
}

/// The framework's own DualSense profile, whose typed elements (adaptive triggers, the
/// touchpad button and its location pads) are real. As the framework's class stands it lists
/// no touch surface with contact state; `touchSurfaces` adds two, as a profile that has them
/// would list them.
final class FakeDualSensePad: GCDualSenseGamepad {
    private let positions = GCController.withExtendedGamepad().extendedGamepad!
    lazy var surfaces = [FakeTouchSurface(positions.leftThumbstick), FakeTouchSurface(positions.rightThumbstick)]
    private let touchSurfaces: Bool
    init(touchSurfaces: Bool) { self.touchSurfaces = touchSurfaces; super.init() }
    override var touchpads: [String: GCDeviceTouchpad] {
        touchSurfaces ? ["Touch Surface 1": surfaces[0], "Touch Surface 2": surfaces[1]] : [:]
    }
}

/// Lights and adaptive triggers for chosen controllers, recording what the manager does. A
/// trigger is logged with its controller's position in `triggered`.
@MainActor final class OutputRecorder {
    final class Light: LightOutput { var rgb: [Float] = [0, 0, 0] }
    final class Trigger: AdaptiveTriggerOutput {
        let name: String
        unowned let recorder: OutputRecorder
        init(_ name: String, _ recorder: OutputRecorder) { self.name = name; self.recorder = recorder }
        func apply(_ effect: AdaptiveTriggerEffect) {
            recorder.triggerLog.append("\(recorder.slot(of: self)) \(name) \(effect)")
        }
    }
    private let lit: [GCController], triggered: [GCController]
    var lights: [Light] = []
    private var pairs: [(controller: GCController, left: Trigger, right: Trigger)] = []
    var triggerLog: [String] = []

    init(lit: [GCController], triggered: [GCController]) {
        self.lit = lit; self.triggered = triggered
        lights = lit.map { _ in Light() }
    }
    func light(for controller: GCController) -> Light? {
        lit.firstIndex { $0 === controller }.map { lights[$0] }
    }
    func triggers(for controller: GCController) -> (left: any AdaptiveTriggerOutput, right: any AdaptiveTriggerOutput)? {
        guard triggered.contains(where: { $0 === controller }) else { return nil }
        if let pair = pairs.first(where: { $0.controller === controller }) { return (pair.left, pair.right) }
        let pair = (controller: controller, left: Trigger("left", self), right: Trigger("right", self))
        pairs.append(pair)
        return (pair.left, pair.right)
    }
    /// Which of the `triggered` controllers this trigger belongs to (its identity, not its
    /// player index, which a departing controller loses first).
    func slot(of trigger: Trigger) -> Int {
        let controller = pairs.first { $0.left === trigger || $0.right === trigger }?.controller
        return triggered.firstIndex { $0 === controller } ?? -1
    }
}
