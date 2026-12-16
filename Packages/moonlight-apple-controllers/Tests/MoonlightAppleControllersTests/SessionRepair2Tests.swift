import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Regressions for the scoped closure of repair 0c26a21d (QA N1–N5, R1 G1–G3 / P7–P10, R2
/// RC1–RC3). Each asserts the host-facing outcome (what the sink accepted last, what is owed,
/// which lifecycle events the client saw), not a helper's counter.
///
/// Generic motion uses the package's injected device and rate gate seam: a GCMotion cannot be
/// constructed in a test, so `receiveMotion` and the GCMotion-backed rate request are not run.
@Suite(.serialized) @MainActor struct SessionRepair2Tests {
    private func gyro(_ x: Float) -> MotionSample { .init(sensor: .gyroscope, x: x, y: 0, z: 0) }
    private func accel(_ x: Float) -> MotionSample { .init(sensor: .accelerometer, x: x, y: 0, z: 0) }
    /// A provider with one GameController that stays connected.
    private func one() -> @MainActor () -> [GCController] {
        let controller = GCController.withExtendedGamepad()
        return { [controller] }
    }

    /// A generic session whose slot 0 presents motion, both sensors admitted at 1 kHz.
    private func motionSession(_ sink: RecordingSink, _ provider: @escaping @MainActor () -> [GCController],
                               delays: [Double] = [0.01, 0.01, 0.01]) -> (ControllerManager, ControllerSession) {
        let manager = ControllerManager(controllerProvider: provider, neutralizationRetryDelays: delays)
        let session = manager.begin(sink: sink)
        session.transportReady()
        presentMotion(manager, slot: 0)
        return (manager, session)
    }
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
    private func nativeSession(_ sink: RecordingSink, _ source: FakeNativeSource,
                               delays: [Double] = [0.01, 0.01, 0.01]) -> (ControllerManager, ControllerSession) {
        let manager = ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: delays)
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        session.transportReady()
        return (manager, session)
    }
    /// The last gyro sample the host accepted, from the sink's log: "zero" or the moving x value.
    private func hostGyro(_ sink: RecordingSink, slot: UInt8 = 0) -> String? {
        for entry in sink.log.reversed() {
            if entry == "zero-gyro \(slot)" { return "zero" }
            let moving = "motion \(slot) \(MotionSensor.gyroscope.rawValue) "
            if entry.hasPrefix(moving) { return String(entry.dropFirst(moving.count)) }
        }
        return nil
    }

    // MARK: Host-held motion truth (QA N1, R1 G1 / P8, R2 RC2)

    // Accepted gyro 3, then a rejected moving 4 (the gate forgets 4 for dedup): the host still
    // integrates 3, so the pause must stop it.
    @Test func aRejectedMovingSampleDoesNotEraseTheHostsMotionAtPause() async {
        let sink = RecordingSink()
        let (manager, session) = motionSession(sink, one())
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        sink.motionResult = .blocked
        manager.deliverGenericMotion([gyro(4)], index: 0, nowMs: 20)
        #expect(hostGyro(sink) == "3.0", "the host holds 3")
        sink.motionResult = .accepted
        session.pause()
        #expect(hostGyro(sink) == "zero", "the pause stopped the host's 3")
        #expect(!session.owesNeutralization)
        session.end()
    }

    // The same fact at end and at removal (they share the stop predicate).
    @Test func aRejectedMovingSampleDoesNotEraseTheHostsMotionAtEndOrRemoval() async throws {
        let first = GCController.withExtendedGamepad()
        var connected = [first]
        let sink = RecordingSink()
        let (manager, session) = motionSession(sink, { connected })
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        sink.motionResult = .blocked
        manager.deliverGenericMotion([gyro(4)], index: 0, nowMs: 20)
        sink.motionResult = .accepted
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: first)
        try await Task.sleep(for: .milliseconds(20))
        #expect(hostGyro(sink) == "zero", "the removal stopped the host's 3")
        session.end()

        let endSink = RecordingSink()
        let (endManager, endSession) = motionSession(endSink, { [first] })
        endManager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        endSink.motionResult = .blocked
        endManager.deliverGenericMotion([gyro(4)], index: 0, nowMs: 20)
        endSink.motionResult = .accepted
        endSession.end()
        #expect(hostGyro(endSink) == "zero", "the end's final release stopped the host's 3")
    }

    // The owner's positive control: a genuinely newer accepted moving gyro supersedes an older
    // rejected zero and keeps moving past the whole retry budget without a false zero or failure.
    @Test func sustainedNewerMotionSupersedesAnOlderRejectedZero() async throws {
        let sink = RecordingSink()
        let (manager, session) = motionSession(sink, one())
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        sink.motionResult = .blocked
        manager.deliverGenericMotion([gyro(0)], index: 0, nowMs: 20)
        #expect(manager.genericZeroOwed == [0], "the older zero was rejected while the host moves")
        sink.motionResult = .accepted
        for step in 0..<8 {
            manager.deliverGenericMotion([gyro(Float(4 + step))], index: 0, nowMs: UInt64(30 + 10 * step))
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!sink.log.contains("zero-gyro 0"), "no obsolete zero while the newer motion continues")
        #expect(hostGyro(sink) == "11.0" && sink.cleanupFailures == 0 && !session.owesNeutralization)
        session.end()
    }

    // R1 parity observation: a native ordinary gyro zero the sink refused while the host moves.
    // The source records the zero it published, so an unchanged zero never comes again.
    @Test func aRejectedNativeOrdinaryZeroIsRetriedWithoutAnotherSample() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .puck)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        session.feedback(slot: 0, .motionRate(.gyroscope, hz: 250))
        source.send(.motion(1, [gyro(3)]))
        await drainMain()
        sink.motionResult = .blocked
        source.send(.motion(1, [gyro(0)]))
        await drainMain()
        #expect(hostGyro(sink) == "3.0" && session.owesNeutralization, "the refused zero is owed")
        sink.motionResult = .accepted
        try await Task.sleep(for: .milliseconds(80))
        #expect(hostGyro(sink) == "zero" && !session.owesNeutralization, "retried without another sample")
        session.end()
    }

    // MARK: Callback transactions (QA N2, N3, N5; R1 G2 / P7a–c, P9; R2 RC1)

    // P7a / RC1: the moving sample's callback pauses and the pause's zero is rejected. The
    // returning older sample must not erase that newer debt; it stays owed and, with the sink
    // still refusing, fails once within the bound.
    @Test func anOlderMovingCallbackDoesNotEraseANewerRejectedPauseZero() async throws {
        let sink = RecordingSink()
        let (manager, session) = motionSession(sink, one())
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        sink.onMotion = { sample in
            if sample == .zero(.gyroscope) { return .blocked }
            if sample == self.gyro(4) { session.pause() }
            return nil
        }
        manager.deliverGenericMotion([gyro(4), accel(7)], index: 0, nowMs: 20)
        #expect(hostGyro(sink) == "4.0" && manager.paused)
        #expect(manager.genericZeroOwed == [0] && session.owesNeutralization, "the pause's zero is still owed")
        #expect(!sink.log.contains("motion 0 \(MotionSensor.accelerometer.rawValue) 7.0"), "nothing of the old batch after the pause")
        try await Task.sleep(for: .milliseconds(120))
        #expect(sink.cleanupFailures == 1, "a sink that keeps refusing hears the failure once")
        session.end()
    }

    // P7b: the first moving sample's callback pauses before any gyro was delivered: the pause
    // saw nothing to stop, but the host took 3 afterwards and must be stopped.
    @Test func aFirstMovingCallbackThatPausesStillStopsTheHost() async {
        let sink = RecordingSink()
        let (manager, session) = motionSession(sink, one())
        sink.onMotion = { sample in
            if sample == self.gyro(3) { sink.onMotion = nil; session.pause() }
            return nil
        }
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        #expect(manager.paused && hostGyro(sink) == "zero", "the host does not keep 3 through the pause")
        #expect(!session.owesNeutralization)
        session.end()
    }

    // P7c and its mirror: a pause from either sample's callback ends the batch.
    @Test func aPauseFromEitherSamplesCallbackEndsTheBatch() async {
        for accelFirst in [true, false] {
            let sink = RecordingSink()
            let (manager, session) = motionSession(sink, one())
            sink.onMotion = { _ in sink.onMotion = nil; session.pause(); return nil }
            manager.deliverGenericMotion(accelFirst ? [accel(1), gyro(3)] : [gyro(3), accel(1)], index: 0, nowMs: 10)
            let afterPause = sink.log.drop { !$0.hasPrefix("motion") }.dropFirst()
            #expect(!afterPause.contains { $0.hasPrefix("motion") }, "no gameplay motion after the pause: \(sink.log)")
            #expect(hostGyro(sink) != "3.0" && !session.owesNeutralization)
            session.end()
        }
    }

    // QA N2: the callback replaces controller A with B in the same slot (a real disconnect
    // notification through the injected provider). A's gate and motion must not be written into
    // B's slot; B starts with its own attachment and no motion.
    @Test func aReturningCallbackWritesNothingIntoAReplacementsSlot() async {
        let a = GCController.withExtendedGamepad(), b = GCController.withExtendedGamepad()
        var connected = [a]
        let sink = RecordingSink()
        let (manager, session) = motionSession(sink, { connected })
        let first = session.attachment(slot: 0)
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        sink.onMotion = { sample in
            guard sample == self.gyro(4) else { return nil }
            sink.onMotion = nil
            connected = [b]
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: a)
            return .accepted
        }
        manager.deliverGenericMotion([gyro(4)], index: 0, nowMs: 20)
        let second = session.attachment(slot: 0)
        #expect(second != nil && second != first, "B has its own attachment")
        #expect(manager.motionGates[0] == nil, "A's gate is not restored into B's slot")
        #expect(manager.genericZeroOwed.isEmpty && !session.owesNeutralization)
        let beforeEnd = sink.log.count
        session.end()
        #expect(!sink.log.dropFirst(beforeEnd).contains("zero-gyro 0"), "A's motion is not B's: B never moved")
    }

    // R1 P9: a resume from a pause's state callback left a later native slot paused, so its
    // first fresh press was dropped while the manager admitted input.
    @Test func aResumeInsideThePauseLeavesEveryNativeSlotResumed() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source)
        for id: UInt64 in [1, 2] {
            source.send(.connected(id, .init(transport: .usb)))
            source.send(.input(id, steamButtonReport(pressed: false)))
        }
        await drainMain()
        var armed = true
        sink.onEachState = { _ in if armed, manager.paused { armed = false; session.resume() } }
        session.pause()
        await drainMain()
        #expect(!manager.paused)
        let before = sink.frames.count
        source.send(.input(2, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(sink.frames.dropFirst(before).contains { $0.slot == 1 && $0.state.buttons == [.a] }, "slot 1's first press")
        session.end()
    }

    // QA N3: the state callback of a report pauses; the same report then began two touches on
    // the paused slot.
    @Test func aPauseFromANativeStateCallbackStopsThatReportsTouches() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamReport()))
        await drainMain()
        sink.onState = { session.pause() }
        source.send(.input(1, steamReport(active: true, leftPadX: 0x40)))
        await drainMain()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(manager.paused)
        #expect(!sink.touches.contains { $0.touch.phase == .began }, "no contact begins on a paused slot: \(sink.touches)")
        #expect(!session.owesNeutralization)
        session.end()
    }

    // QA N5: a retry accepts a blocked arrival while its callback pauses (the pause's refresh
    // would offer the same arrival again). One arrival, one attachment.
    @Test func anArrivalAcceptedAcrossACallbackPauseCommitsOnce() async {
        let sink = RecordingSink()
        sink.arrivalResults = [.blocked]
        let manager = ControllerManager(controllerProvider: one(),
                                        neutralizationRetryDelays: [5])
        var attached: [ControllerAttachment] = [], removed = 0
        manager.onEvent = { event in
            if case .attached(_, _, let attachment) = event { attached.append(attachment) }
            if case .removed = event { removed += 1 }
        }
        let session = manager.begin(sink: sink)
        #expect(sink.arrivals.isEmpty && attached.isEmpty, "blocked first")
        sink.onArrival = { session.pause() }
        session.retryOwedNeutralization()
        #expect(manager.paused && sink.arrivals.count == 1 && attached.count == 1 && removed == 0)
        #expect(session.attachment(slot: 0) == attached.last)
        session.end()
    }

    // The same transaction for retries nested in an arrival callback, generic and native.
    @Test func aRetryNestedInAnArrivalCallbackDoesNotOfferItAgain() async {
        let sink = RecordingSink()
        sink.arrivalResults = [.blocked]
        let manager = ControllerManager(controllerProvider: one(),
                                        neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        sink.onArrival = { session.retryOwedNeutralization() }
        session.retryOwedNeutralization()
        #expect(sink.arrivals.count == 1, "generic: one accepted arrival")
        session.end()

        let nativeSink = RecordingSink(), source = FakeNativeSource()
        nativeSink.arrivalResults = [.blocked]
        let (_, nativeSession) = nativeSession(nativeSink, source, delays: [5])
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        nativeSink.onArrival = { nativeSession.retryOwedNeutralization() }
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(nativeSink.arrivals.count == 1 && nativeSession.attachment(slot: 0) != nil, "native: one accepted arrival")
        nativeSession.end()
    }

    // A native moving sample whose callback pauses: the host took it after the pause's stop.
    @Test func aNativeMovingCallbackThatPausesStillStopsTheHost() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .puck)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        session.feedback(slot: 0, .motionRate(.gyroscope, hz: 250))
        source.send(.motion(1, [gyro(3)]))
        await drainMain()
        sink.onMotion = { sample in
            if sample == self.gyro(5) { sink.onMotion = nil; session.pause() }
            return nil
        }
        source.send(.motion(1, [gyro(5), accel(2)]))
        await drainMain()
        #expect(manager.paused && hostGyro(sink) == "zero", "the host does not keep 5 through the pause")
        #expect(!sink.log.contains("motion 0 \(MotionSensor.accelerometer.rawValue) 2.0") && !session.owesNeutralization)
        session.end()
    }

    // MARK: Lifecycle continuity (QA N4, R1 G3 / P10, R2 RC3)

    /// Two attached generic controllers depart together; `pauseInside` arms a one-shot pause.
    private func departTwo(pauseInside: (RecordingSink, ControllerManager, ControllerSession) -> Void) async throws
        -> (removed: [UInt8], published: [ControllerAttachment], removedAttachments: [ControllerAttachment], owes: Bool) {
        let first = GCController.withExtendedGamepad(), second = GCController.withExtendedGamepad()
        var connected = [first, second]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [0.01, 0.01])
        var published: [ControllerAttachment] = [], removed: [UInt8] = [], removedAttachments: [ControllerAttachment] = []
        let session = manager.begin(sink: sink)
        published = [session.attachment(slot: 0), session.attachment(slot: 1)].compactMap { $0 }
        pauseInside(sink, manager, session)
        let previous = manager.onEvent
        manager.onEvent = { event in
            if case .removed(let slot, let attachment) = event { removed.append(slot); removedAttachments.append(attachment) }
            previous?(event)
        }
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: first)
        try await Task.sleep(for: .milliseconds(60))
        let owes = session.owesNeutralization
        #expect(manager.paused)
        session.end()
        return (removed, published, removedAttachments, owes)
    }

    @Test func aPauseInsideARemovalNeutralLosesNoRemovedEvent() async throws {
        let result = try await departTwo { sink, _, session in
            var armed = true
            sink.onEachState = { frame in if armed, frame.state == .neutral { armed = false; session.pause() } }
        }
        #expect(result.published.count == 2)
        #expect(result.removed.sorted() == [0, 1] && Set(result.removedAttachments) == Set(result.published),
                "each published attachment is removed once: \(result.removed)")
        #expect(!result.owes)
    }

    @Test func aPauseInsideARemovedEventLosesNoOtherRemovedEvent() async throws {
        let result = try await departTwo { _, manager, session in
            var armed = true
            manager.onEvent = { event in if armed, case .removed = event { armed = false; session.pause() } }
        }
        #expect(result.removed.sorted() == [0, 1] && Set(result.removedAttachments) == Set(result.published),
                "each published attachment is removed once: \(result.removed)")
        #expect(!result.owes)
    }
}
