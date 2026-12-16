import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// A sink that records what it took before it runs the client's own code, the order a consumer
/// with a synchronous observer has: it enqueues the event, its observer pauses (or ends) the
/// session, and only then the call returns accepted. Repeated cleanup can be refused.
@MainActor private final class AdmitFirstSink: ControllerSink {
    var accepted: [String] = []
    var stateOffers: [ControllerInputState] = []
    var zeroOffers = 0
    var neutralOffers = 0
    /// From now on only the first gyro zero / neutral state is accepted; a redundant one is
    /// refused. Clears what setup recorded.
    var refuseRedundantCleanup = false {
        didSet { accepted = []; stateOffers = []; zeroOffers = 0; neutralOffers = 0 }
    }
    var failures = 0
    var afterAcceptedMotion: ((MotionSample) -> Void)?
    var afterAcceptedState: ((ControllerInputState) -> Void)?

    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery { .accepted }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        stateOffers.append(state)
        if state == .neutral {
            neutralOffers += 1
            if refuseRedundantCleanup, neutralOffers > 1 { return .blocked }
        }
        accepted.append("state \(state.buttons.rawValue)")
        if let hook = afterAcceptedState { afterAcceptedState = nil; hook(state) }
        return .accepted
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery { .accepted }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery {
        if sample == .zero(.gyroscope) {
            zeroOffers += 1
            if refuseRedundantCleanup, zeroOffers > 1 { return .blocked }
        }
        accepted.append(sample == .zero(.gyroscope) ? "zero" : "\(sample.sensor.rawValue):\(sample.x)")
        if let hook = afterAcceptedMotion { afterAcceptedMotion = nil; hook(sample) }
        return .accepted
    }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
    func releaseHeldInput() -> ControllerDelivery { .accepted }
    func inputCleanupFailed() { failures += 1 }
}

/// Regressions for the scoped closure of repair 2 (864958da): QA T1–T3, R1 H1 / P11, R2 F1–F5.
/// The selected contract is non-reentrant delivery: the sink is never called while one of its
/// calls is running; what the client changes from inside a call applies at once, and its
/// deliveries follow once the outer operation has recorded its own result.
///
/// Each test asserts the host-facing outcome (what the sink accepted last, what is owed, which
/// lifecycle the client saw), from the reviewer's own oracle. Generic motion uses the injected
/// device and gate seam (a GCMotion cannot be constructed in a test).
@Suite(.serialized) @MainActor struct SessionRepair3Tests {
    private func gyro(_ x: Float) -> MotionSample { .init(sensor: .gyroscope, x: x, y: 0, z: 0) }

    private func presentMotion(_ manager: ControllerManager, slot: Int) {
        guard let (device, _) = manager.genericDevices[slot] else { Issue.record("slot \(slot) not announced"); return }
        var features = device.features
        features.insert(.motion)
        let motion = ControllerDevice(route: device.route, kind: device.kind, features: features, buttons: device.buttons)
        manager.genericDevices[slot] = (motion, .complete(motion))
        var gate = MotionRateGate()
        gate.setRate(.gyroscope, hz: 1000); gate.setRate(.accelerometer, hz: 1000)
        manager.motionGates[slot] = gate
    }
    private func nativeSession(_ sink: any ControllerSink, _ source: FakeNativeSource,
                               delays: [Double] = [0.005, 0.005]) -> (ControllerManager, ControllerSession) {
        let manager = ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: delays)
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        session.transportReady()
        return (manager, session)
    }
    /// Presses A on a generic pad and delivers the change through the installed handler.
    private func press(_ pad: GCExtendedGamepad, _ button: GCControllerButtonInput) {
        let callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; button.setValue(1); pad.valueChangedHandler = callback
        callback?(pad, button)
    }

    // MARK: Cleanup follows the outer result (QA T1 / P1; the commit-boundary regression)

    // QA T1: the consumer took gyro 3 and 4 and then paused from its observer. Its cleanup zero
    // must come after the outer gyro 4 is recorded: once, with no obsolete debt and no false
    // failure when a redundant zero would be refused. Before repair 3 the nested zero came
    // first and the returning gyro 4 made a second, refused zero and a cleanup failure.
    @Test func cleanupAfterAnAcceptedMovingSampleIsOfferedOnceAfterIt() async throws {
        let controller = GCController.withExtendedGamepad()
        let sink = AdmitFirstSink()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink)
        presentMotion(manager, slot: 0)
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        sink.refuseRedundantCleanup = true
        sink.afterAcceptedMotion = { _ in session.pause() }
        manager.deliverGenericMotion([gyro(4)], index: 0, nowMs: 20)
        #expect(sink.accepted.filter { !$0.hasPrefix("state") } == ["2:4.0", "zero"], "the host took 3 (before), 4, then rest")
        #expect(sink.zeroOffers == 1)
        #expect(!session.owesNeutralization)
        try await Task.sleep(for: .milliseconds(80))
        #expect(sink.zeroOffers == 1 && sink.failures == 0, "a host already at accepted rest never fails")
        session.end()
    }

    // R1 H1 / P11 and R2 F3, both placements of the consumer's admission: a generic state
    // callback pauses, and the outer press is accepted. After the call the paused host is
    // neutral, offered once after the press (a redundant neutral would be refused).
    @Test(arguments: [false, true])
    func aPressAcceptedAroundAPauseFromItsOwnCallIsNeutralizedAfterIt(admitFirst: Bool) async throws {
        let controller = GCController.withExtendedGamepad()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.005, 0.005])
        let pad = try #require(controller.extendedGamepad)
        if admitFirst {
            let sink = AdmitFirstSink()
            let session = manager.begin(sink: sink)
            sink.refuseRedundantCleanup = true
            sink.afterAcceptedState = { _ in session.pause() }
            press(pad, pad.buttonA)
            try await Task.sleep(for: .milliseconds(40))
            #expect(manager.paused)
            #expect(sink.accepted.suffix(2) == ["state \(ControllerButtons.a.rawValue)", "state 0"], "\(sink.accepted)")
            #expect(sink.neutralOffers == 1 && sink.failures == 0 && !session.owesNeutralization)
            session.end()
        } else {
            let sink = RecordingSink()
            let session = manager.begin(sink: sink)
            sink.onState = { session.pause() }      // runs before the sink records the outer press
            press(pad, pad.buttonA)
            try await Task.sleep(for: .milliseconds(40))
            #expect(manager.paused)
            #expect(sink.frames.last?.state == .neutral, "accepted outer press must not stay held: \(sink.frames)")
            #expect(sink.frames.suffix(2).map(\.state.buttons) == [.a, []])
            #expect(!session.owesNeutralization && sink.cleanupFailures == 0)
            session.end()
        }
    }

    // MARK: Newest rate request wins (QA T2, R2 F1)

    // QA T2 (generic, gate half): a rate written from inside a motion call stays; the returning
    // batch writes back no older copy of the gate. The GCMotion-backed request is exercised by
    // QA's exact-method extraction, rerun against this source.
    @Test func aGateChangedFromInsideAMotionCallIsNotOverwritten() async {
        let controller = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [controller] })
        let session = manager.begin(sink: sink)
        presentMotion(manager, slot: 0)
        sink.onMotion = { _ in
            sink.onMotion = nil
            manager.motionGates[0]?.setRate(.gyroscope, hz: 250)
            return nil
        }
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        var expected = MotionRateGate()
        expected.setRate(.gyroscope, hz: 1000); expected.setRate(.accelerometer, hz: 1000)
        _ = expected.admit(gyro(3), nowMs: 10)
        expected.setRate(.gyroscope, hz: 250)
        #expect(manager.motionGates[0] == expected, "the newer rate written inside the call is the gate's")
        session.end()
    }

    // R2 F1: the outer gyro-0 request offers its zero; that call asks for 250. The source's last
    // request is 250 and the slot admits gyro again. Before repair 3 the source heard [250, 0].
    @Test func theNewestNativeRateRequestIsTheSourcesLast() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .puck)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        session.feedback(slot: 0, .motionRate(.gyroscope, hz: 250))
        source.send(.motion(1, [gyro(3)]))
        await drainMain()
        source.rates = []
        sink.onMotion = { sample in
            if sample == .zero(.gyroscope) {
                sink.onMotion = nil
                session.feedback(slot: 0, .motionRate(.gyroscope, hz: 250))
            }
            return .accepted
        }
        session.feedback(slot: 0, .motionRate(.gyroscope, hz: 0))
        #expect(source.rates.map(\.1) == [0, 250])
        source.send(.motion(1, [gyro(5)]))
        await drainMain()
        #expect(sink.log.last == "motion 0 2 5.0", "the slot admits gyro at the newer rate")
        session.end(); source.finishStop(); await drainMain()
    }

    // MARK: Arrivals (QA T3, R2 F2, R2 F5)

    // QA T3: two native connections whose arrivals were blocked; the first accepted arrival
    // asks for a retry from its own call. Exactly two accepted arrivals, on distinct slots,
    // each with one handle. Before repair 3 slot 0 was accepted twice.
    @Test func twoPendingNativeArrivalsTakeTwoSlotsOnce() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source, delays: [5])
        var attached: [(UInt8, ControllerAttachment)] = []
        manager.onEvent = { if case .attached(let slot, _, let handle) = $0 { attached.append((slot, handle)) } }
        sink.arrivalResult = .blocked
        for id: UInt64 in [1, 2] { source.send(.connected(id, .init(transport: .usb))); source.send(.input(id, steamButtonReport(pressed: false))) }
        await drainMain()
        sink.arrivalResult = .accepted
        var nested = 0
        sink.onArrival = { nested += 1; session.retryOwedNeutralization() }
        session.retryOwedNeutralization()
        await drainMain()
        #expect(sink.arrivals.map(\.slot).sorted() == [0, 1], "\(sink.arrivals.map(\.slot))")
        #expect(attached.map(\.0).sorted() == [0, 1] && Set(attached.map(\.1)).count == 2)
        #expect(nested == 1)
        session.end(); source.finishStop(); await drainMain()
    }

    // R2 F2: inside A's arrival call, A disconnects and B takes its slot. A's transaction
    // retires (the host hears A's removal), B gets its own arrival and handle without another
    // hotplug, and B's fresh press reaches the host. Before repair 3 B was never announced.
    @Test func aReplacementDuringAnArrivalGetsItsOwnArrival() async throws {
        let first = GCController.withExtendedGamepad(), replacement = GCController.withExtendedGamepad()
        var connected = [first]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [0.005, 0.005])
        sink.onArrival = {
            connected = [replacement]
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: first)
        }
        let session = manager.begin(sink: sink)
        try await Task.sleep(for: .milliseconds(30))
        #expect(sink.arrivals.count == 2, "A's accepted arrival, then B's own")
        #expect(session.attachment(slot: 0) != nil)
        #expect(sink.frames.contains { $0.slots == 0 && $0.state == .neutral }, "A's accepted arrival was retired by its removal")
        let pad = try #require(replacement.extendedGamepad)
        press(pad, pad.buttonA)
        #expect(sink.frames.last?.state.buttons == [.a], "B's fresh press is usable")
        #expect(!session.owesNeutralization)
        session.end()
    }

    // R2 F5: the accepted native arrival's own call pauses and resumes. The slot commits for
    // the resume's epoch: the queued paused-epoch press is rejected, the resume baseline
    // filters held A, and a fresh B reaches the host as B (8192), not A+B (12288).
    @Test func anArrivalThatPausesAndResumesUsesTheResumeBaseline() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source, delays: [5])
        sink.onArrival = {
            session.pause()
            source.send(.input(1, steamButtonReport(pressed: true)))
            session.resume()
        }
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        #expect(source.resumes == [2])
        #expect(!manager.paused && sink.arrivals.count == 1 && session.attachment(slot: 0) != nil)
        #expect(sink.frames.allSatisfy { $0.state.buttons.isEmpty })
        var bytes = [UInt8](repeating: 0, count: 46)
        bytes[0] = 0x45; bytes[2] = 3
        let heldAPlusFreshB = try #require(bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
        #expect(heldAPlusFreshB.state.buttons == [.a, .b])
        source.send(.input(1, heldAPlusFreshB))
        await drainMain()
        #expect(sink.frames.last?.state.buttons == [.b], "\(sink.frames)")
        session.end(); source.finishStop(); await drainMain()
    }

    // QA T3 (reservation half): a GameController that connects inside a native arrival's call
    // cannot take the slot that arrival holds; each gets its own slot and arrival. Before
    // repair 3 the controller took slot 0 and the accepted native arrival was abandoned.
    @Test func aControllerConnectingDuringANativeArrivalTakesAnotherSlot() async throws {
        let pad = GCController.withExtendedGamepad()
        var connected: [GCController] = []
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        session.transportReady()
        sink.onArrival = {
            connected = [pad]
            NotificationCenter.default.post(name: .GCControllerDidConnect, object: pad)
        }
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        try await Task.sleep(for: .milliseconds(20))
        #expect(sink.arrivals.map(\.slot) == [0, 1], "\(sink.arrivals.map(\.slot))")
        #expect(session.attachment(slot: 0) != nil && session.attachment(slot: 1) != nil)
        #expect(!sink.frames.contains { $0.slots & 1 == 0 }, "the native slot was never removed")
        session.end(); source.finishStop(); await drainMain()
    }

    // MARK: The sink is never re-entered

    // A controller that leaves while the sink is inside a state call: the sink is not called
    // again until that call returns; then the host takes the removal before the client's
    // `.removed` event. Before repair 3 the removal was delivered inside the running call.
    @Test func aDisconnectInsideASinkCallIsDeliveredAfterIt() async throws {
        @MainActor final class NestingSink: ControllerSink {
            var depth = 0, maxDepth = 0
            var log: [String] = []
            var onState: (() -> Void)?
            private func enter<T>(_ entry: String, _ body: () -> T) -> T {
                depth += 1; maxDepth = max(maxDepth, depth); log.append(entry)
                defer { depth -= 1 }
                return body()
            }
            func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
                enter("arrival \(slot)") { .accepted }
            }
            func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
                enter("state \(slot) \(slots)") {
                    if let hook = onState { onState = nil; hook() }
                    return .accepted
                }
            }
            func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery { enter("touch") { .accepted } }
            func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery { enter("motion") { .accepted } }
            func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { enter("battery") { .accepted } }
            func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { enter("attributes") { .accepted } }
            func releaseHeldInput() -> ControllerDelivery { enter("release") { .accepted } }
            func inputCleanupFailed() { log.append("failed") }
        }
        let first = GCController.withExtendedGamepad(), second = GCController.withExtendedGamepad()
        var connected = [first, second]
        let sink = NestingSink()
        let manager = ControllerManager(controllerProvider: { connected })
        manager.onEvent = { if case .removed(let slot, _) = $0 { sink.log.append("removed \(slot) depth \(sink.depth)") } }
        let session = manager.begin(sink: sink)
        sink.log = []
        sink.onState = {
            connected = [first]
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: second)
        }
        let pad = try #require(first.extendedGamepad)
        press(pad, pad.buttonA)
        try await Task.sleep(for: .milliseconds(20))
        #expect(sink.maxDepth == 1, "the sink is never called while one of its calls is running")
        #expect(sink.log == ["state 0 3", "state 1 1", "removed 1 depth 0"], "\(sink.log)")
        session.end()
    }

    // MARK: Bounded settling

    // A client that pauses or resumes from every state call cannot spin the main actor: the
    // operation returns, and what is still owed goes to the bounded retry, failing at most once.
    @Test func aClientReenteringFromEveryCallIsBounded() async throws {
        let controller = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.005, 0.005])
        let session = manager.begin(sink: sink)
        sink.onEachState = { _ in if manager.paused { session.resume() } else { session.pause() } }
        let pad = try #require(controller.extendedGamepad)
        press(pad, pad.buttonA)
        let offers = sink.offeredFrames.count
        #expect(offers < 40, "settling is bounded: \(offers) offers")
        try await Task.sleep(for: .milliseconds(60))
        #expect(sink.cleanupFailures <= 1)
        sink.onEachState = nil
        session.end()
    }

    // MARK: Contacts across a rate request (R2 F4)

    // R2 F4, through the real BLE link's dedup: two touches begin; the release report's state
    // call asks for accelerometer 100. Both touch ends still reach the host, and nothing is owed.
    @Test func aRateRequestInsideAReleaseKeepsBothTouchEnds() async throws {
        final class GATT: SteamControllerGATT {
            func writeFeature(_ bytes: [UInt8]) {}
            func readFeature() {}
            func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool { true }
        }
        let sink = RecordingSink(), source = FakeNativeSource(), gatt = GATT()
        let (_, session) = nativeSession(sink, source)
        let link = SteamControllerBLELink(connectionID: 1, gatt: gatt, now: 0) { source.send(NativeSteamControllerEvent($0)) }
        func notify(active: Bool, now: TimeInterval) {
            var bytes = [UInt8](repeating: 0, count: 45)
            if active { bytes[1] = 1; bytes[3] = 0x20; bytes[4] = 0x22 }
            link.notified(reportID: 0x45, payload: bytes, now: now)
        }
        notify(active: false, now: 0); await drainMain()
        notify(active: true, now: 0.001); await drainMain()
        #expect(sink.touches.filter { $0.touch.phase == .began }.count == 2)
        sink.onState = { session.feedback(slot: 0, .motionRate(.accelerometer, hz: 100)) }
        notify(active: false, now: 0.002); await drainMain()
        for i in 3..<10 { notify(active: false, now: Double(i) / 1000) }
        await drainMain()
        try await Task.sleep(for: .milliseconds(30))
        #expect(sink.touches.filter { $0.touch.phase == .ended }.count == 2, "\(sink.touches.map(\.touch.phase))")
        #expect(!session.owesNeutralization)
        session.end(); source.finishStop(); await drainMain()
    }

    // MARK: End from inside a call

    // A session without a native source, ended from inside a state call: its final release is
    // offered once that call returns, and it is quiescent only after that. Before repair 3 it
    // was quiescent (and the release already offered) inside the call that ended it.
    @Test func aSourcelessEndInsideACallIsQuiescentOnlyAfterItsFinalRelease() async throws {
        let controller = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [controller] })
        let session = manager.begin(sink: sink)
        let pad = try #require(controller.extendedGamepad)
        var insideCall: (quiescent: Bool, offers: Int)?
        sink.onState = {
            session.end()
            insideCall = (session.isQuiescent, sink.offeredFrames.count)
        }
        let before = sink.offeredFrames.count
        press(pad, pad.buttonA)
        #expect(insideCall?.quiescent == false, "not quiescent before its final release")
        #expect(insideCall?.offers == before, "no sink call inside the call that ended the session")
        #expect(sink.frames.last == .init(slot: 0, slots: 0, state: .neutral), "the final release followed")
        #expect(session.isQuiescent)
        await session.waitUntilQuiescent()
    }
}
