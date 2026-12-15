import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// A native source on the test's thread. Its stop completion is held until `finishStop()`, as a
/// real source completes only after its own queue has restored the controller.
final class FakeNativeSource: NativeSteamControllerSource, @unchecked Sendable {
    var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
    var starts = 0, stops = 0
    var rates: [(MotionSensor, UInt16)] = []
    var haptics: [[UInt8]] = [], settings: [UInt8] = [], rumbles: [(UInt16, UInt16)] = []
    var resumes: [UInt64] = []
    var cached: [UInt64: SteamControllerReport] = [:]
    private var pendingStops: [@Sendable () -> Void] = []
    var completeStopsImmediately = false

    func send(_ event: NativeSteamControllerEvent) {
        if case .input(let id, let report) = event { cached[id] = report }
        publish?(event)
    }
    func start() { starts += 1 }
    func stop(completion: @escaping @Sendable () -> Void) {
        stops += 1
        if completeStopsImmediately { completion() } else { pendingStops.append(completion) }
    }
    func finishStop() { let pending = pendingStops; pendingStops = []; for completion in pending { completion() } }
    func rumble(id: UInt64, low: UInt16, high: UInt16) { rumbles.append((low, high)) }
    func haptic(id: UInt64, report: [UInt8]) { haptics.append(report) }
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) { settings.append(command) }
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) { rates.append((sensor, hz)) }
    func resumeInput(epoch: UInt64) {
        resumes.append(epoch)
        for (id, report) in cached.sorted(by: { $0.key < $1.key }) { publish?(.baseline(id, report, epoch: epoch)) }
    }
}

/// Lets queued main-queue work (native events hop through it) run.
@MainActor func drainMain() async {
    for _ in 0..<3 { await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } } }
}

/// Waits, polling the main actor, until `condition` holds or `limit` passes; returns whether it
/// held. A scheduled retry is main-actor work: parallel suites (their controller notifications
/// refresh every live manager) or a loaded simulator can delay it past any fixed sleep, so a test
/// waits for the outcome it checks and then asserts that outcome exactly.
@MainActor func eventually(within limit: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

@Suite(.serialized) @MainActor struct ControllerManagerTests {
    private func nativeSession(_ sink: RecordingSink, _ source: FakeNativeSource, delays: [Double] = [0.01, 0.01, 0.01],
                               manager: ControllerManager? = nil) -> (ControllerManager, ControllerSession) {
        let manager = manager ?? ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: delays)
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        session.transportReady()
        return (manager, session)
    }

    private func attachMoving(_ session: ControllerSession, _ source: FakeNativeSource) async {
        source.send(.connected(1, .init(transport: .puck)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        session.feedback(slot: 0, .motionRate(.gyroscope, hz: 250))
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 3, y: 0, z: 0)]))
        await drainMain()
    }

    // MARK: Construction and ownership

    @Test func constructionStartsNothingUntilASessionsTransportIsReady() async {
        var provided = 0, made = 0
        let manager = ControllerManager(controllerProvider: { provided += 1; return [] })
        #expect(provided == 0, "no controller observation at construction")
        let sink = RecordingSink()
        let session = manager.begin(sink: sink, nativeSource: { _ in made += 1; return nil })
        #expect(provided == 1 && made == 0, "no native source (and no permission prompt) before transport readiness")
        session.transportReady()
        #expect(made == 1)
        session.transportReady()
        #expect(made == 1, "one source per session")
        session.end()
    }

    @Test func endedSessionReleasesItsSinkAndRetryTasksKeepNothingAlive() async {
        let source = FakeNativeSource()
        source.completeStopsImmediately = true
        weak var released: RecordingSink?
        var session: ControllerSession?
        let manager = ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: [5])
        do {
            let sink = RecordingSink()
            released = sink
            sink.motionResult = .blocked
            session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
            session?.transportReady()
            sink.motionResult = .accepted
            await attachMoving(session!, source)
            sink.motionResult = .blocked
            session?.pause()                          // a pending retry task now exists
            #expect(session?.owesNeutralization == true)
        }
        session?.end()
        #expect(released == nil, "neither the manager, its retry task nor a callback keeps the sink")
        #expect(session?.isActive == false && session?.owesNeutralization == false)
        #expect(session?.feedback(slot: 0, .rumble(low: 1, high: 1)) == .ended)
    }

    // MARK: Quiescent end

    @Test func endCompletesOnlyAfterTheSourceFinishesItsCleanup() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source)
        await attachMoving(session, source)
        session.end()
        #expect(source.stops == 1 && !session.isActive && !session.isQuiescent, "generation retired, I/O not yet quiet")
        #expect(sink.frames.last == .init(slot: 0, slots: 0, state: .neutral), "the slot was released first")
        // A late event from the stopped capture cannot reach the next session.
        let next = RecordingSink()
        let replacement = manager.begin(sink: next)
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(next.frames.isEmpty && next.arrivals.isEmpty)
        var waited = false
        let waiter = Task { @MainActor in await session.waitUntilQuiescent(); waited = true }
        await drainMain()
        #expect(!waited)
        source.finishStop()
        await drainMain()
        await waiter.value
        #expect(waited && session.isQuiescent)
        session.end()
        #expect(source.stops == 1, "ending again does not stop twice")
        replacement.end()
        #expect(replacement.isQuiescent, "a session without a native source is quiescent at once")
    }

    @Test func cancelledWaitReturnsWithoutCancellingCleanup() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        session.end()
        let waiter = Task { @MainActor in await session.waitUntilQuiescent() }
        await drainMain()
        waiter.cancel()
        await waiter.value
        #expect(!session.isQuiescent, "the waiter left; cleanup continues")
        source.finishStop()
        await drainMain()
        #expect(session.isQuiescent)
    }

    @Test func endFromTheSinksFailureCallbackIsSafeAndFailsOnce() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        await attachMoving(session, source)
        sink.onCleanupFailure = { session.end() }   // the client ends its stream from the callback
        sink.motionResult = .blocked
        session.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(sink.cleanupFailures == 1 && !session.isActive && source.stops == 1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.cleanupFailures == 1)
    }

    // MARK: Admission and debt

    @Test func rejectedPauseNeutralIsOwedRetriedAndSettledByALaterState() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source, delays: [10])
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(sink.frames.last?.state.buttons == [.a])
        sink.stateResult = .blocked
        session.pause()
        #expect(manager.stateOwed.isEmpty && session.owesNeutralization, "the slot owes it: the host may still hold A")
        #expect(session.retryOwedNeutralization())
        sink.stateResult = .accepted
        #expect(!session.retryOwedNeutralization())
        #expect(sink.frames.last == .init(slot: 0, slots: 1, state: .neutral))
        session.end()
    }

    @Test func removalNeutralTheSinkRejectsIsRetriedWhileInputFlows() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source, delays: [0.01, 0.01, 0.01, 0.01])
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        sink.stateResult = .blocked
        source.send(.removed(1))
        await drainMain()
        #expect(manager.stateOwed == [0], "the smaller mask was not taken")
        sink.stateResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(manager.stateOwed.isEmpty && sink.frames.last == .init(slot: 0, slots: 0, state: .neutral))
        #expect(sink.cleanupFailures == 0)
        session.end()
    }

    @Test func exhaustedDebtFailsTheSessionOnceAndAReplacementNever() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source)
        await attachMoving(session, source)
        sink.releaseResult = .blocked
        session.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(sink.cleanupFailures == 1 && sink.releases >= 4, "client release retried, then one failure")
        #expect(session.isActive, "the client decides how to end; the session does not detach silently")
        // A replacement on the same manager never fails for the old session's debt.
        let next = RecordingSink(), nextSource = FakeNativeSource()
        let (_, replacement) = nativeSession(next, nextSource, manager: manager)
        replacement.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(next.cleanupFailures == 0 && sink.cleanupFailures == 1)
        replacement.end()
    }

    @Test func failedNativeArrivalIsRetriedByTheNextReport() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .bluetooth)))
        source.send(.attributes(1, SteamControllerAttributes(transport: .bluetooth)))
        sink.arrivalResult = .blocked
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        #expect(sink.arrivals.isEmpty && sink.frames.isEmpty, "not attached: no input for an unannounced slot")
        sink.arrivalResult = .accepted
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        #expect(sink.arrivals.count == 1 && sink.log == ["attributes 0 bluetooth"], "metadata kept for the retry")
        session.end()
    }

    // MARK: Identity

    @Test func aReusedSlotIsANewControllerAndOldEventsCannotReachIt() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        var events: [ControllerManager.Event] = []
        let manager = ControllerManager(controllerProvider: { [] })
        manager.onEvent = { events.append($0) }
        let (_, session) = nativeSession(sink, source, manager: manager)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        session.pause()
        source.send(.removed(1))                        // truthful removal while paused
        await drainMain()
        #expect(sink.frames.last == .init(slot: 0, slots: 0, state: .neutral))
        source.send(.connected(2, .init(transport: .usb)))
        source.send(.input(2, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(sink.arrivals.map(\.slot) == [0, 0], "the new link takes the free slot")
        session.resume()
        await drainMain()
        // The old link's late events are not the new controller's.
        source.send(.baseline(1, steamButtonReport(pressed: false), epoch: 2))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        #expect(sink.arrivals.count == 2, "a stale link does not attach again from a baseline")
        // The new controller's held A stays filtered until released; the first fresh press works.
        source.send(.input(2, steamButtonReport(pressed: false)))
        source.send(.input(2, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(sink.frames.last?.state.buttons == [.a] && sink.frames.last?.slot == 0)
        let attached = events.compactMap { if case .attached(_, _, let attachment) = $0 { attachment } else { nil } }
        let removed = events.compactMap { if case .removed(0, let attachment) = $0 { attachment } else { nil } }
        #expect(attached.count == 2 && attached[0] != attached[1], "the reused slot is a new attachment")
        #expect(removed == [attached[0]])
        session.end()
    }

    @Test func staleSessionHandleCannotAffectAReplacement() async {
        let first = RecordingSink(), source = FakeNativeSource()
        let (manager, old) = nativeSession(first, source)
        let second = RecordingSink(), nextSource = FakeNativeSource()
        let (_, current) = nativeSession(second, nextSource, manager: manager)
        old.pause(); old.resume(); old.transportReady()
        #expect(!manager.paused && nextSource.starts == 1 && source.starts == 1)
        #expect(old.feedback(slot: 0, .steamHaptic([0x80])) == .ended)
        #expect(!old.retryOwedNeutralization())
        old.end()
        #expect(current.isActive, "ending a stale handle ends nothing")
        current.end()
    }

    @Test func feedbackNamesItsRouteAndPausedEffectsWait() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(9, .init(transport: .bluetooth)))
        source.send(.input(9, steamButtonReport(pressed: false)))
        await drainMain()
        let pulse: [UInt8] = [SteamHapticReport.pulse, 0, 1, 0, 0, 0, 2, 0]
        #expect(session.feedback(slot: 0, .rumble(low: 10, high: 20)) == .accepted(.nativeSteam(connection: 9)))
        #expect(session.feedback(slot: 0, .steamSettings(command: 0x87, triples: [20, 1, 0])) == .accepted(.nativeSteam(connection: 9)))
        #expect(session.feedback(slot: 0, .steamHaptic(pulse)) == .accepted(.nativeSteam(connection: 9)))
        #expect(session.feedback(slot: 3, .steamHaptic(pulse)) == .unsupported)
        session.pause()
        #expect(session.feedback(slot: 0, .rumble(low: 10, high: 20)) == .paused)
        #expect(session.feedback(slot: 0, .steamHaptic(pulse)) == .paused)
        #expect(session.feedback(slot: 0, .rumble(low: 0, high: 0)) == .accepted(.nativeSteam(connection: 9)), "a stop still applies")
        #expect(source.rumbles.first! == (10, 20) && source.rumbles.contains { $0 == (0, 0) })
        session.end()
    }

    // MARK: Generic GameController debt (moved from Swiftlight's hub tests)

    private func genericSession(_ sink: RecordingSink, _ controller: GCController, manager: ControllerManager? = nil)
        -> (ControllerManager, ControllerSession) {
        let manager = manager ?? ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink)
        session.transportReady()
        presentMotion(manager)
        return (manager, session)
    }
    /// A GCMotion cannot be constructed in a test: present slot 0 as a motion controller.
    private func presentMotion(_ manager: ControllerManager) {
        guard let (device, _) = manager.genericDevices[0] else { Issue.record("slot 0 not announced"); return }
        var features = device.features
        features.insert(.motion)
        let motion = ControllerDevice(route: device.route, kind: device.kind, features: features, buttons: device.buttons)
        manager.genericDevices[0] = (motion, .complete(motion))
    }
    private func gyro(_ x: Float) -> MotionSample { .init(sensor: .gyroscope, x: x, y: 0, z: 0) }

    // An accepted gyro sample settles owed generic debt (no failure at the next pause): a zero,
    // or a moving sample that gives the host a current rate. A rejected zero or an admitted and
    // accepted accelerometer zero does not.
    @Test func anAcceptedOrdinaryGyroZeroSettlesGenericDebtAndAnAdmittedAccelerometerZeroDoesNot() async throws {
        let controller = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let (manager, session) = genericSession(sink, controller)
        var gate = MotionRateGate()
        gate.setRate(.gyroscope, hz: 1000)
        gate.setRate(.accelerometer, hz: 1000)   // so the accelerometer sample is actually admitted
        manager.motionGates[0] = gate
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        #expect(sink.log.last == "motion 0 2 3.0")
        sink.motionResult = .blocked
        session.pause()
        #expect(manager.genericZeroOwed == [0], "pause zero rejected: owed")
        session.resume()                          // resume before the budget runs out
        #expect(manager.genericZeroOwed == [0], "debt kept through resume")
        manager.deliverGenericMotion([gyro(0)], index: 0, nowMs: 20)
        #expect(manager.genericZeroOwed == [0], "a rejected ordinary zero does not settle it")
        sink.motionResult = .accepted
        manager.deliverGenericMotion([.init(sensor: .accelerometer, x: 0, y: 0, z: 0)], index: 0, nowMs: 30)
        #expect(sink.log.last == "motion 0 1 0.0", "the accelerometer zero was admitted and accepted")
        #expect(manager.genericZeroOwed == [0], "an accepted accelerometer zero does not settle gyro debt")
        manager.deliverGenericMotion([gyro(0)], index: 0, nowMs: 40)
        #expect(sink.log.last == "zero-gyro 0")
        #expect(manager.genericZeroOwed.isEmpty, "the accepted ordinary zero settles it")
        sink.motionResult = .blocked
        manager.deliverGenericMotion([gyro(2)], index: 0, nowMs: 50)
        manager.deliverGenericMotion([gyro(0)], index: 0, nowMs: 60)
        #expect(manager.genericZeroOwed.isEmpty, "the host accepted rest and never took 2: a rejected zero owes nothing")
        sink.motionResult = .accepted
        manager.deliverGenericMotion([gyro(1)], index: 0, nowMs: 70)
        sink.motionResult = .blocked
        manager.deliverGenericMotion([gyro(0)], index: 0, nowMs: 75)
        #expect(manager.genericZeroOwed == [0], "the host integrates 1: its rejected zero is owed")
        sink.motionResult = .accepted
        manager.deliverGenericMotion([gyro(1)], index: 0, nowMs: 77)
        #expect(manager.genericZeroOwed.isEmpty, "an accepted moving sample gives the host a current rate")
        manager.deliverGenericMotion([gyro(0)], index: 0, nowMs: 80)   // at rest again, accepted
        sink.motionResult = .blocked              // admission blocked again
        session.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(sink.cleanupFailures == 0, "no failure for debt that no longer exists")
        session.end()
    }

    // A's generic debt (its pause zero and its takeover zero both rejected) is retired when B
    // takes over with the same physical controller; B is never failed for A's debt.
    @Test func previousSessionsGenericDebtNeverFailsAReplacement() async throws {
        let controller = GCController.withExtendedGamepad()
        let a = RecordingSink(), b = RecordingSink()
        let (manager, first) = genericSession(a, controller)
        var gate = MotionRateGate(); gate.setRate(.gyroscope, hz: 1000)
        manager.motionGates[0] = gate
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        a.motionResult = .blocked
        first.pause()
        #expect(manager.genericZeroOwed == [0])
        b.motionResult = .blocked
        let second = manager.begin(sink: b)       // direct takeover; A's zero rejected again
        presentMotion(manager)
        #expect(b.arrivals.count == 1 && b.arrivals.last?.slot == 0, "same controller, same slot on B")
        #expect(manager.genericZeroOwed.isEmpty, "A's debt retired with A")
        second.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(a.cleanupFailures == 0 && b.cleanupFailures == 0)
        second.end()
    }

    @Test func localInputGoesToTheHandlerOnlyOutsideAnAdmittingSession() async {
        let controller = GCController.withExtendedGamepad()
        let pad = try! #require(controller.extendedGamepad)
        let manager = ControllerManager(controllerProvider: { [controller] })
        var local: [ControllerManager.LocalInput] = []
        pad.buttonA.setValue(1)
        manager.setLocalInputHandler({ _, input in local.append(input) })
        #expect(local == [.attached(ExtendedGamepadInput.state(pad))], "what is held at registration")
        let sink = RecordingSink()
        let session = manager.begin(sink: sink)
        #expect(!manager.deliversLocalInput)
        session.pause()
        #expect(manager.deliversLocalInput, "a paused session gives input back to the local route")
        session.end()
        #expect(manager.deliversLocalInput)
        manager.setLocalInputHandler(nil)
        #expect(!manager.deliversLocalInput)
    }
}
