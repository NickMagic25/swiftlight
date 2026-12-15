import CoreHaptics
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Xbox Series and other GameController routes (slice 05): controls and actuators are read from
/// the route the framework gives, never from a model name. GameController objects for a real
/// controller cannot be created in tests; these views subclass the framework's own types and
/// borrow real button elements from a snapshot gamepad, so the manager reads them through the
/// same properties it reads on hardware. They do not show what any OS exposes for a physical
/// controller.
@Suite(.serialized) @MainActor struct GenericControllerQualificationTests {
    // GameStream wire bits (moonlight-common-c Limelight.h), written literally as the oracle.
    static let misc: UInt32 = 0x200000
    static let paddles: [UInt32] = [0x010000, 0x020000, 0x040000, 0x080000]

    private func press(_ button: GCControllerButtonInput, _ value: Float, _ pad: GCExtendedGamepad) {
        let callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; button.setValue(value); pad.valueChangedHandler = callback
        callback?(pad, button)
    }

    // MARK: Xbox Share and Elite paddles

    @Test func anXboxSeriesShareButtonReachesTheHostAsTheMiscButton() throws {
        let view = XboxView(share: true)
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: sink)
        let device = try #require(sink.arrivals.first?.device)
        #expect(device.kind == .xbox)
        #expect(device.buttons.rawValue & Self.misc == Self.misc, "Share is a control this route reads")
        #expect(Self.paddles.allSatisfy { device.buttons.rawValue & $0 == 0 }, "a Series controller has no paddles")
        sink.frames = []
        press(try #require(view.pad.buttonShare), 1, view.pad)
        #expect(sink.frames.map(\.state.buttons.rawValue) == [Self.misc])
        press(try #require(view.pad.buttonShare), 0, view.pad)
        #expect(sink.frames.map(\.state.buttons.rawValue) == [Self.misc, 0])
        session.end()
    }

    @Test(arguments: 0..<4)
    func anEliteControllersPaddleReachesTheHostAsItsPaddleButton(paddle: Int) throws {
        let view = XboxView(share: true, paddles: true)
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: sink)
        let device = try #require(sink.arrivals.first?.device)
        #expect(Self.paddles.allSatisfy { device.buttons.rawValue & $0 == $0 })
        sink.frames = []
        let element = try #require(view.paddle(paddle))
        press(element, 1, view.pad)
        #expect(sink.frames.map(\.state.buttons.rawValue) == [Self.paddles[paddle]])
        session.end()
    }

    /// While streaming, the system's screenshot gesture on Share is the host's button; ending the
    /// session gives the element its own preference back.
    @Test func shareIsClaimedFromTheSystemOnlyWhileStreaming() throws {
        let view = XboxView(share: true)
        let share = try #require(view.pad.buttonShare)
        share.preferredSystemGestureState = .alwaysReceive
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: RecordingSink())
        #expect(share.preferredSystemGestureState == .disabled)
        session.end()
        #expect(share.preferredSystemGestureState == .alwaysReceive)
    }

    /// Mixed controllers: an Xbox Series controller and a plain gamepad. Each slot advertises
    /// and reports only its own controls.
    @Test func eachControllerReportsOnlyItsOwnControls() throws {
        let xbox = XboxView(share: true)
        let plain = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [xbox, plain] })
        let session = manager.begin(sink: sink)
        #expect(sink.arrivals.map(\.slot) == [0, 1])
        #expect(sink.arrivals[0].device.buttons.rawValue & Self.misc == Self.misc)
        #expect(sink.arrivals[1].device.buttons.rawValue & (Self.misc | Self.paddles.reduce(0, |)) == 0)
        sink.frames = []
        press(try #require(xbox.pad.buttonShare), 1, xbox.pad)
        let plainPad = try #require(plain.extendedGamepad)
        press(plainPad.buttonA, 1, plainPad)
        #expect(sink.frames.map { [UInt32($0.slot), $0.state.buttons.rawValue] } == [[0, Self.misc], [1, 0x1000]])
        session.end()
    }

    // MARK: Two-motor rumble on the controller's own actuators

    /// A controller with separate handle actuators plays the host's low-frequency motor on the
    /// left handle and the high-frequency motor on the right, as GameController's own guidance
    /// describes (left as woofer, right as tweeter); a motor at zero is not driven.
    @Test func twoMotorRumblePlaysEachMotorOnItsOwnHandle() throws {
        let haptics = FakeHaptics([.default, .all, .handles, .leftHandle, .rightHandle])
        let view = XboxView(share: true, haptics: haptics)
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: RecordingSink())
        #expect(session.feedback(slot: 0, .rumble(low: 0x8000, high: 0)) == .accepted(.gameController))
        #expect(haptics.requested == [.leftHandle], "the low motor alone: \(haptics.requested)")
        haptics.requested = []
        #expect(session.feedback(slot: 0, .rumble(low: 0, high: 0xFFFF)) == .accepted(.gameController))
        #expect(haptics.requested == [.rightHandle], "the high motor alone: \(haptics.requested)")
        session.end()
    }

    /// Control: a controller whose only actuator locality is the guaranteed default keeps the
    /// single combined engine.
    @Test func aControllerWithoutHandleLocalitiesUsesItsDefaultActuator() throws {
        let haptics = FakeHaptics([.default, .all])
        let view = XboxView(share: false, haptics: haptics)
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: RecordingSink())
        #expect(session.feedback(slot: 0, .rumble(low: 0x8000, high: 0)) == .accepted(.gameController))
        #expect(haptics.requested == [.default])
        session.end()
    }

    /// Targeted feedback: rumble for slot 1 asks only slot 1's controller for an engine.
    @Test func rumbleReachesOnlyTheAddressedController() throws {
        let first = FakeHaptics([.default, .all, .handles, .leftHandle, .rightHandle])
        let second = FakeHaptics([.default, .all, .handles, .leftHandle, .rightHandle])
        let manager = ControllerManager(controllerProvider: { [XboxView(share: true, haptics: first), XboxView(share: true, haptics: second)] })
        let session = manager.begin(sink: RecordingSink())
        #expect(session.feedback(slot: 1, .rumble(low: 0x4000, high: 0x4000)) == .accepted(.gameController))
        #expect(first.requested.isEmpty)
        #expect(Set(second.requested) == [.leftHandle, .rightHandle])
        session.end()
    }

    // MARK: The motor plan (literal values)

    @Test func theTwoMotorPlanSplitsOnlyAcrossHandleActuators() {
        let handles: Set<GCHapticsLocality> = [.default, .all, .handles, .leftHandle, .rightHandle]
        #expect(ControllerManager.rumbleActuators(handles, low: 0xFFFF, high: 0) == [
            .init(locality: .leftHandle, intensity: 1, sharpness: 0), .init(locality: .rightHandle, intensity: 0, sharpness: 1)])
        #expect(ControllerManager.rumbleActuators(handles, low: 0, high: 0) == [
            .init(locality: .leftHandle, intensity: 0, sharpness: 0), .init(locality: .rightHandle, intensity: 0, sharpness: 1)])
        // One handle reported alone is not a pair: the default actuator keeps the combined motor.
        #expect(ControllerManager.rumbleActuators([.default, .all, .leftHandle], low: 0xFFFF, high: 0) == [
            .init(locality: .default, intensity: 1, sharpness: 0)])
        #expect(ControllerManager.rumbleActuators([.default, .all], low: 0, high: 0xFFFF) == [
            .init(locality: .default, intensity: 1, sharpness: 1)])
        #expect(ControllerManager.triggerActuators([.default, .all, .leftTrigger], left: 1, right: 1) == nil)
        #expect(ControllerManager.triggerActuators([.default, .all, .triggers, .leftTrigger, .rightTrigger], left: 0, right: 0xFFFF) == [
            .init(locality: .leftTrigger, intensity: 0, sharpness: 1), .init(locality: .rightTrigger, intensity: 1, sharpness: 1)])
    }

    // MARK: Trigger rumble

    @Test func triggerActuatorsAreAFeatureOnlyWhenTheRouteReportsBoth() throws {
        let both = FakeHaptics([.default, .all, .triggers, .leftTrigger, .rightTrigger])
        let one = FakeHaptics([.default, .all, .leftTrigger])
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [XboxView(share: true, haptics: both), XboxView(share: true, haptics: one), XboxView(share: true)] })
        let session = manager.begin(sink: sink)
        #expect(sink.arrivals.map { $0.device.features.contains(.triggerRumble) } == [true, false, false])
        #expect(sink.arrivals.map { $0.device.features.contains(.rumble) } == [true, true, false])
        session.end()
    }

    @Test func triggerRumblePlaysOnTheAddressedTriggersAndStops() throws {
        let haptics = FakeHaptics([.default, .all, .handles, .leftHandle, .rightHandle, .triggers, .leftTrigger, .rightTrigger])
        let manager = ControllerManager(controllerProvider: { [XboxView(share: true, haptics: haptics)] })
        let session = manager.begin(sink: RecordingSink())
        #expect(session.feedback(slot: 0, .triggerRumble(left: 0x4000, right: 0)) == .accepted(.gameController))
        #expect(haptics.requested == [.leftTrigger])
        haptics.requested = []
        #expect(session.feedback(slot: 0, .triggerRumble(left: 0, right: 0)) == .accepted(.gameController), "a stop")
        #expect(haptics.requested.isEmpty, "a stop asks for no engine")
        session.end()
    }

    /// A trigger-capable controller (slot 0) beside one with handle actuators only (slot 1) and a
    /// native Steam link (slot 2): only slot 0 takes trigger rumble, and only its actuators are
    /// asked for an engine.
    @Test func triggerRumbleIsRefusedWhereTheRouteHasNoTriggerActuators() async throws {
        let triggers = FakeHaptics([.default, .all, .triggers, .leftTrigger, .rightTrigger])
        let handles = FakeHaptics([.default, .all, .handles, .leftHandle, .rightHandle])
        let source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [XboxView(share: true, haptics: triggers), XboxView(share: true, haptics: handles)] })
        let session = manager.begin(sink: RecordingSink(), presentation: { .complete($0) },
                                    nativeSource: { publish in source.publish = publish; return source })
        session.transportReady()
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        #expect(session.feedback(slot: 2, .triggerRumble(left: 1, right: 1)) == .unsupported, "a native Steam link")
        #expect(session.feedback(slot: 1, .triggerRumble(left: 1, right: 1)) == .unsupported, "handles only")
        #expect(session.feedback(slot: 3, .triggerRumble(left: 1, right: 1)) == .unsupported, "an empty slot")
        #expect(triggers.requested.isEmpty && handles.requested.isEmpty, "nothing refused reached an actuator")
        #expect(session.feedback(slot: 0, .triggerRumble(left: 1, right: 1)) == .accepted(.gameController), "control")
        #expect(triggers.requested == [.leftTrigger, .rightTrigger] && handles.requested.isEmpty)
        session.end()
    }

    /// New trigger effects wait for resume; a stop still applies while paused. Feedback to a
    /// departed attachment or an ended session is refused.
    @Test func triggerRumbleFollowsPauseDepartureAndEnd() throws {
        let haptics = FakeHaptics([.default, .all, .triggers, .leftTrigger, .rightTrigger])
        let view = XboxView(share: true, haptics: haptics)
        var connected: [GCController] = [view]
        let manager = ControllerManager(controllerProvider: { connected })
        let session = manager.begin(sink: RecordingSink())
        let attachment = try #require(session.attachment(slot: 0))
        session.pause()
        #expect(session.feedback(slot: 0, .triggerRumble(left: 1, right: 0)) == .paused)
        #expect(session.feedback(slot: 0, .triggerRumble(left: 0, right: 0)) == .accepted(.gameController))
        session.resume()
        #expect(session.feedback(to: attachment, .triggerRumble(left: 0, right: 0x8000)) == .accepted(.gameController))
        #expect(haptics.requested == [.rightTrigger])
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(session.feedback(to: attachment, .triggerRumble(left: 1, right: 1)) == .detached)
        session.end()
        #expect(session.feedback(slot: 0, .triggerRumble(left: 1, right: 1)) == .ended)
    }
}

/// A GameController view of an Xbox controller: the framework's own Xbox profile, with real
/// button elements borrowed from a snapshot gamepad.
@MainActor final class XboxView: GCController {
    let pad: FakeXboxPad
    private let actuators: GCDeviceHaptics?
    init(share: Bool, paddles: Bool = false, haptics: GCDeviceHaptics? = nil) {
        pad = FakeXboxPad(share: share, paddles: paddles)
        actuators = haptics
    }
    override var extendedGamepad: GCExtendedGamepad? { pad }
    override var productCategory: String { GCProductCategoryXboxOne }
    override var vendorName: String? { "Xbox Wireless Controller" }
    override var haptics: GCDeviceHaptics? { actuators }
    func paddle(_ index: Int) -> GCControllerButtonInput? {
        [pad.paddleButton1, pad.paddleButton2, pad.paddleButton3, pad.paddleButton4][index]
    }
}

final class FakeXboxPad: GCXboxGamepad {
    private let base = GCController.withExtendedGamepad().extendedGamepad!
    private let extra = GCController.withExtendedGamepad().extendedGamepad!
    private let share: Bool, paddles: Bool
    init(share: Bool, paddles: Bool) { self.share = share; self.paddles = paddles }
    override var buttonA: GCControllerButtonInput { base.buttonA }
    override var buttonB: GCControllerButtonInput { base.buttonB }
    override var buttonX: GCControllerButtonInput { base.buttonX }
    override var buttonY: GCControllerButtonInput { base.buttonY }
    override var dpad: GCControllerDirectionPad { base.dpad }
    override var leftShoulder: GCControllerButtonInput { base.leftShoulder }
    override var rightShoulder: GCControllerButtonInput { base.rightShoulder }
    override var leftTrigger: GCControllerButtonInput { base.leftTrigger }
    override var rightTrigger: GCControllerButtonInput { base.rightTrigger }
    override var leftThumbstick: GCControllerDirectionPad { base.leftThumbstick }
    override var rightThumbstick: GCControllerDirectionPad { base.rightThumbstick }
    override var leftThumbstickButton: GCControllerButtonInput? { base.leftThumbstickButton }
    override var rightThumbstickButton: GCControllerButtonInput? { base.rightThumbstickButton }
    override var buttonMenu: GCControllerButtonInput { base.buttonMenu }
    override var buttonOptions: GCControllerButtonInput? { base.buttonOptions }
    override var buttonHome: GCControllerButtonInput? { base.buttonHome }
    override var buttonShare: GCControllerButtonInput? { share ? extra.buttonA : nil }
    override var paddleButton1: GCControllerButtonInput? { paddles ? extra.buttonB : nil }
    override var paddleButton2: GCControllerButtonInput? { paddles ? extra.buttonX : nil }
    override var paddleButton3: GCControllerButtonInput? { paddles ? extra.buttonY : nil }
    override var paddleButton4: GCControllerButtonInput? { paddles ? extra.leftShoulder : nil }
}

/// The actuator localities a controller reports, recording each engine the manager asks for.
/// Engine creation is delegated to CoreHaptics' own device engine, which this Mac cannot drive
/// for a controller, so no playback is observed here.
final class FakeHaptics: GCDeviceHaptics {
    let localities: Set<GCHapticsLocality>
    var requested: [GCHapticsLocality] = []
    init(_ localities: Set<GCHapticsLocality>) { self.localities = localities }
    override var supportedLocalities: Set<GCHapticsLocality> { localities }
    override func createEngine(withLocality locality: GCHapticsLocality) -> CHHapticEngine? {
        requested.append(locality); return nil
    }
}
