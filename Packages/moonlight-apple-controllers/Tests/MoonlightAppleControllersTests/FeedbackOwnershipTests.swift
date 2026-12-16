import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Ownership of feedback and contact debt beyond the reviewers' probes (QA/R2 files in this
/// target): an exhausted actuator stays bounded on later requests, haptic knowledge belongs to
/// the exact controller and each actuator keeps its own working route, departed contact ends
/// reach their client through the bounded retry, and a slot owing them is not reused until they
/// are accepted. Scripted outputs and sinks; nothing here is physical playback or host behavior.
@Suite(.serialized) @MainActor struct FeedbackOwnershipTests {
    @Test func anExhaustedActuatorIsNotAskedAgainWhileItsSiblingKeepsPlaying() {
        let left = OutputLab(rejecting: Set(HapticRoute.allCases)), right = OutputLab(rejecting: [])
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all, .leftHandle, .rightHandle]))
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in locality == .leftHandle ? left.make(locality) : right.make(locality) }
        let session = manager.begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        _ = session.feedback(slot: 0, .rumble(low: 0xFFFF, high: 0x2000))
        #expect(left.made == 3, "each route once, then nothing more for that actuator")
        #expect(left.attempts.count == 3)
        #expect(right.plays.map(\.locality) == [.rightHandle, .rightHandle])
        session.end()
    }

    /// An injected output whose play ends the session: cleanup has run before the effect it
    /// returns is recorded, so the operation stops that effect itself and starts nothing more.
    @Test func anEffectReturnedAfterItsOutputEndedTheSessionIsStopped() {
        let lab = OutputLab(rejecting: [])
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all, .leftHandle, .rightHandle]))
        let manager = ControllerManager(controllerProvider: { [view] })
        var session: ControllerSession?
        manager.hapticOutputs = { _, locality in
            let output = lab.make(locality)
            output.onPlay = { session?.end() }
            return output
        }
        session = manager.begin(sink: RecordingSink())
        _ = session?.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        #expect(lab.plays.map(\.locality) == [.leftHandle], "the right handle is not started for an ended session")
        #expect(lab.outputs.flatMap(\.effects).map(\.stopped) == [true])
        #expect(lab.outputs.map(\.stopped) == [true])
    }

    @Test func aWorkingRouteIsTheControllersOwnNotItsSlots() {
        let oldLab = OutputLab(rejecting: [.patternPlayer]), nextLab = OutputLab(rejecting: [])
        let oldHaptics = FakeHaptics([.default, .all]), nextHaptics = FakeHaptics([.default, .all])
        let old = XboxView(share: false, haptics: oldHaptics), next = XboxView(share: false, haptics: nextHaptics)
        var connected: [GCController] = [old]
        let manager = ControllerManager(controllerProvider: { connected })
        manager.hapticOutputs = { owner, locality in owner === oldHaptics ? oldLab.make(locality) : nextLab.make(locality) }
        let first = manager.begin(sink: RecordingSink())
        _ = first.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(oldLab.plays.map(\.route) == [.eventPlayer])
        first.end()
        connected = [next]
        let second = manager.begin(sink: RecordingSink())
        _ = second.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(nextLab.attempts.map(\.route) == [.patternPlayer], "another controller starts from the first route")
        second.end()
        connected = [old]
        let third = manager.begin(sink: RecordingSink())
        _ = third.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(oldLab.attempts.map(\.route).suffix(2) == [.patternPlayer, .eventPlayer],
                "a controller that left while unobserved relearns its route, bounded as for any controller")
        third.end()
    }

    @Test func aDepartedContactsRefusedEndReachesItsClientThroughTheBoundedRetry() async throws {
        let view = DualSenseView()
        var connected: [GCController] = [view]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [0.005, 0.005])
        let session = manager.begin(sink: sink)
        let surface = view.pad.surfaces[0]
        surface.state = .down; surface.position.setValueForXAxis(0.5, yAxis: 0.5)
        view.pad.valueChangedHandler?(view.pad, surface)
        sink.touchResult = .blocked
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(sink.touches.map(\.touch.phase) == [.began])
        #expect(session.owesNeutralization, "the end is owed although the removal state was accepted")
        sink.touchResult = .accepted
        try await Task.sleep(for: .milliseconds(60))
        #expect(sink.touches.map(\.touch) == [
            ControllerTouch(phase: .began, surface: 0, finger: 0, x: 0.75, y: 0.25, pressure: 1),
            ControllerTouch(phase: .ended, surface: 0, finger: 0, x: 0, y: 0, pressure: 0)])
        #expect(!session.owesNeutralization)
        #expect(sink.cleanupFailures == 0)
        session.end()
        #expect(sink.touches.count == 2, "settled debt is not offered again at the end")
    }

    /// A route that worked for one actuator is only where another starts; each keeps the route
    /// that works for it, so later requests ask nothing more and report nothing more.
    @Test func eachActuatorKeepsTheRouteThatWorksForIt() {
        let left = OutputLab(rejecting: [.patternPlayer]), right = OutputLab(rejecting: [.eventPlayer, .patternData])
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all, .leftHandle, .rightHandle]))
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in locality == .leftHandle ? left.make(locality) : right.make(locality) }
        var routes: [HapticRoute] = []
        manager.onEvent = { if case .hapticsRoute(_, let route) = $0 { routes.append(route) } }
        let session = manager.begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        #expect(left.attempts.map(\.route) == [.patternPlayer, .eventPlayer])
        #expect(right.attempts.map(\.route) == [.eventPlayer, .patternPlayer], "the hint first, then the first untried route")
        _ = session.feedback(slot: 0, .rumble(low: 0xFFFF, high: 0x2000))
        #expect(left.plays.map(\.route) == [.eventPlayer, .eventPlayer])
        #expect(right.plays.map(\.route) == [.patternPlayer, .patternPlayer])
        #expect(left.attempts.count == 3 && right.attempts.count == 3, "a known route is asked first and only")
        #expect(routes == [.eventPlayer, .patternPlayer], "each newly learned route once; nothing on later requests")
        session.end()
    }

    /// The wire names a contact by slot and finger only. While a departed contact's end is owed,
    /// its slot is not given to another controller; once the end is accepted, it is free again.
    @Test func aSlotOwingAContactEndIsNotReusedUntilTheEndIsAccepted() throws {
        let old = DualSenseView(), next = DualSenseView(), later = XboxView(share: false)
        var connected: [GCController] = [old]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let surface = old.pad.surfaces[0]
        surface.state = .down; surface.position.setValueForXAxis(0.5, yAxis: 0.5)
        old.pad.valueChangedHandler?(old.pad, surface)
        sink.touchResult = .blocked
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: old)
        connected = [next]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: next)
        #expect(session.attachment(slot: 0) == nil, "slot 0 still owes its departed contact's end")
        #expect(session.attachment(slot: 1) != nil)
        sink.touchResult = .accepted
        _ = session.retryOwedNeutralization()
        #expect(!session.owesNeutralization)
        #expect(sink.touches.map(\.slot) == [0, 0])
        #expect(sink.touches.map(\.touch.phase) == [.began, .ended])
        connected = [next, later]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: later)
        #expect(session.attachment(slot: 0) != nil, "the settled slot is free again")
        session.end()
    }

    /// A later request can be handed the very engine an older request is still using (it is the
    /// cached one). When the older call then fails, that engine belongs to the later request:
    /// it is neither stopped nor taken out of the cache.
    @Test func anOlderFailureLeavesTheEngineALaterRequestIsUsing() {
        let engine = SharedEngine()
        var made = 0
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all]))
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, _ in made += 1; return engine }
        let session = manager.begin(sink: RecordingSink())
        #expect(session.feedback(slot: 0, .rumble(low: 0x8000, high: 0)) == .accepted(.gameController))
        var stopsAfterLaterRequest = -1
        engine.onStart = {
            session.pause(); session.resume()
            #expect(session.feedback(slot: 0, .rumble(low: 0x4000, high: 0)) == .accepted(.gameController))
            stopsAfterLaterRequest = engine.stops
        }
        engine.failAfterHook = true
        _ = session.feedback(slot: 0, .rumble(low: 0xFFFF, high: 0))
        #expect(engine.effects.count == 2)
        #expect(engine.effects.last?.stopped == false, "the later request's effect keeps playing")
        #expect(engine.stops == stopsAfterLaterRequest, "the older failure stops nothing of the later request")
        let madeBefore = made
        #expect(session.feedback(slot: 0, .rumble(low: 0x2000, high: 0)) == .accepted(.gameController))
        #expect(made == madeBefore, "the engine is still the cached one")
        session.end()
    }

    /// A request retired inside the call that then fails reports no failure and learns nothing:
    /// the session that asked for it is gone.
    @Test(arguments: [false, true])
    func aRetiredRequestsFailureIsNotReported(fromPlay: Bool) {
        let output = FailingOnce(fromPlay: fromPlay)
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all]))
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, _ in output }
        var events: [ControllerManager.Event] = []
        manager.onEvent = { event in
            switch event { case .hapticsFailed, .hapticsRoute: events.append(event); default: break }
        }
        let session = manager.begin(sink: RecordingSink())
        output.hook = { session.pause() }
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(events.isEmpty, "no failure is reported for a request retired during the failing call")
        session.end()
    }

    /// A departed contact can become owed after another controller already took its slot: the
    /// controller left from inside the call that offered its contact. Its end then waits while
    /// the later attachment holds the slot, rather than ending that attachment's contact.
    @Test func anEndOwedAfterItsSlotWasRetakenDoesNotEndTheNewContact() throws {
        let old = DualSenseView(), next = DualSenseView()
        var connected: [GCController] = [old]
        let sink = HeldTouchSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let oldAttachment = try #require(session.attachment(slot: 0))
        sink.onBegan = {
            sink.rejectEnds = true
            connected = [next]
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: old)
        }
        down(old)
        let current = try #require(session.attachment(slot: 0))
        #expect(current != oldAttachment, "the later controller holds the slot")
        #expect(session.owesNeutralization, "the departed contact's end is owed")
        down(next)
        #expect(sink.held[0] == [0])
        sink.rejectEnds = false
        _ = session.retryOwedNeutralization()
        down(next)
        #expect(sink.held[0] == [0], "the owed end does not end the later attachment's contact")
        #expect(sink.touches.filter { $0.phase == .ended }.isEmpty)
        session.end()
    }

    /// A controller turned away while every slot owes contact ends waits for them, and only
    /// while it is still connected: one that left meanwhile is not admitted when they settle,
    /// and nothing is admitted while they stay owed.
    @Test(arguments: [false, true])
    func aWaitingControllerIsAdmittedOnlyWhileItStaysConnected(leavesFirst: Bool) async throws {
        let old = (0..<4).map { _ in DualSenseView() }, waiting = DualSenseView()
        var connected: [GCController] = old
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        for view in old { down(view) }
        sink.touchResult = .blocked
        connected = [waiting]
        for view in old { NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view) }
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: waiting)
        _ = session.retryOwedNeutralization()
        try await Task.sleep(for: .milliseconds(20))
        #expect((0..<4).allSatisfy { session.attachment(slot: $0) == nil }, "every slot still owes its ends")
        #expect(sink.arrivals.count == 4)
        if leavesFirst {
            connected = []
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: waiting)
        }
        sink.touchResult = .accepted
        _ = session.retryOwedNeutralization()
        try await Task.sleep(for: .milliseconds(20))
        #expect(!session.owesNeutralization)
        let attached = (0..<4).filter { session.attachment(slot: $0) != nil }
        #expect(attached == (leavesFirst ? [] : [0]))
        #expect(sink.arrivals.count == (leavesFirst ? 4 : 5))
        #expect((waiting.pad.valueChangedHandler != nil) == !leavesFirst)
        session.end()
    }

    private func down(_ view: DualSenseView) {
        let surface = view.pad.surfaces[0]
        surface.state = surface.state == .up ? .down : .moving
        surface.position.setValueForXAxis(0.5, yAxis: 0.5)
        view.pad.valueChangedHandler?(view.pad, surface)
    }
}

@MainActor private final class SharedEngine: HapticOutput {
    var effects: [FakeOutput.Effect] = []
    var stops = 0
    var onStart: (() -> Void)?
    var failAfterHook = false
    func start() throws {
        guard let hook = onStart else { return }
        onStart = nil
        hook()
        if failAfterHook { throw NSError(domain: "scripted-output", code: 1) }
    }
    func stop() { stops += 1 }
    func play(_ route: HapticRoute, intensity: Float, sharpness: Float) throws -> any HapticEffect {
        let effect = FakeOutput.Effect(); effects.append(effect); return effect
    }
}

@MainActor private final class FailingOnce: HapticOutput {
    let fromPlay: Bool
    var hook: (() -> Void)?
    init(fromPlay: Bool) { self.fromPlay = fromPlay }
    private func fail() throws {
        guard let action = hook else { return }
        hook = nil; action()
        throw NSError(domain: "scripted-output", code: 2)
    }
    func start() throws { if !fromPlay { try fail() } }
    func stop() {}
    func play(_ route: HapticRoute, intensity: Float, sharpness: Float) throws -> any HapticEffect {
        if fromPlay { try fail() }
        return FakeOutput.Effect()
    }
}

@MainActor private final class HeldTouchSink: ControllerSink {
    var rejectEnds = false
    var onBegan: (() -> Void)?
    var held: [UInt8: Set<UInt32>] = [:]
    var touches: [ControllerTouch] = []
    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery { .accepted }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery { .accepted }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        if touch.phase == .began, let hook = onBegan { onBegan = nil; hook() }
        if rejectEnds && touch.phase == .ended { return .blocked }
        touches.append(touch)
        if touch.phase == .ended { held[slot, default: []].remove(touch.finger) } else { held[slot, default: []].insert(touch.finger) }
        return .accepted
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery { .accepted }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
    func releaseHeldInput() -> ControllerDelivery { .accepted }
    func inputCleanupFailed() {}
}
