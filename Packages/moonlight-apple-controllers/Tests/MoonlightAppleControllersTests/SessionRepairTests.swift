import Foundation
import GameController
#if os(macOS)
import IOKit.hid
#endif
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Regressions for the stage-3 review findings (QA Q1–Q8, R1 F1–F5, R2-1..3). Each drives the
/// public session API with a recording sink, and where a source deduplicates reports, the real
/// source code (the Bluetooth LE link, the Mac HID reader) rather than a slot helper.
@Suite(.serialized) @MainActor struct SessionRepairTests {
    private func nativeSession(_ sink: RecordingSink, _ source: FakeNativeSource, delays: [Double] = [0.01, 0.01, 0.01],
                               manager: ControllerManager? = nil) -> (ControllerManager, ControllerSession) {
        let manager = manager ?? ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: delays)
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        session.transportReady()
        return (manager, session)
    }

    private func press(_ button: GCControllerButtonInput, _ value: Float, _ pad: GCExtendedGamepad) {
        let callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; button.setValue(value); pad.valueChangedHandler = callback
        callback?(pad, button)
    }

    // MARK: Q1, R1 F5, R2-2: ending from a sink callback

    // R1 P6 / QA reentrant-arrival: ending inside the arrival held a mutating access to the
    // arrival metadata across the call (an exclusivity trap), then kept attaching.
    @Test func endFromTheArrivalCallbackRetiresTheSessionAndNothingFollows() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        sink.onArrival = { session.end(); sink.ended = true }
        source.send(.connected(1, .init(transport: .bluetooth)))
        source.send(.attributes(1, SteamControllerAttributes(transport: .bluetooth)))
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(!session.isActive && source.stops == 1)
        // Session ownership (repair 4): the client accepted slot 0's arrival in the call that
        // ended the session, so its final release is that slot's removal, and nothing else: no
        // metadata, touch or gameplay. Before repair 4 nothing followed, and the host kept slot 0.
        #expect(sink.callsAfterEnd == ["state 0 0 0"] && sink.log.isEmpty, "only the removal after end: \(sink.callsAfterEnd)")
        #expect(!session.isQuiescent, "quiescence waits for the source")
        source.finishStop()
        await drainMain()
        #expect(session.isQuiescent)
    }

    // R1 P5 / R2-2: a state callback during end's own releases ended the session again; the
    // nested call found no source and announced quiescence before the source finished.
    @Test func endFromAStateCallbackDuringEndDoesNotQuiesceBeforeTheSource() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        var nested = 0
        sink.onState = { nested += 1; session.end() }
        session.end()
        #expect(nested == 1 && source.stops == 1)
        #expect(!session.isQuiescent, "the source still owns its cleanup")
        source.finishStop()
        await drainMain()
        #expect(session.isQuiescent)
    }

    // QA reentrant-state: the slot carried on after the state callback ended the session and
    // began a touch on the ended sink.
    @Test func endFromAStateCallbackStopsTheRestOfThatUpdate() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamReport()))
        await drainMain()
        sink.onState = { session.end(); sink.ended = true }
        source.send(.input(1, steamReport(active: true)))   // A and both pads
        await drainMain()
        // Repair 3 (non-reentrant delivery): the final release is offered after the callback
        // that ended the session returns, so it is the only call recorded after `end()`.
        // Before repair 3 it was offered inside `end()` and nothing at all followed.
        #expect(sink.callsAfterEnd == ["state 0 0 0"], "\(sink.callsAfterEnd)")
        #expect(sink.touches.allSatisfy { $0.touch.phase != .began })
        source.finishStop()
    }

    // R1 P4: ending inside a state offered by a refresh left later controllers with live
    // routes, a player LED and claimed system gestures.
    @Test func endFromAStateCallbackDuringRefreshInstallsNoFurtherRoute() async {
        let first = GCController.withExtendedGamepad(), second = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [first, second] })
        let session = manager.begin(sink: sink)
        session.transportReady()
        session.pause()
        sink.onState = { session.end(); sink.ended = true }
        session.resume()                                    // the resume refresh offers each slot's state
        #expect(!session.isActive)
        #expect(second.extendedGamepad?.valueChangedHandler == nil && second.playerIndex == .indexUnset)
        #expect(first.extendedGamepad?.valueChangedHandler == nil && first.playerIndex == .indexUnset)
        // Repair 3: only the final releases follow the callback that ended the session (the
        // removal of each slot, in order); before repair 3 they ran inside `end()`.
        #expect(sink.callsAfterEnd == ["state 0 2 0", "state 1 0 0"], "\(sink.callsAfterEnd)")
    }

    // A callback during the final releases may begin the next session; the ending one does not
    // tear its routes down afterwards, and the new session is not failed by the old one.
    @Test func aSessionBegunFromTheFinalReleasesKeepsItsRoutes() async {
        let controller = GCController.withExtendedGamepad()
        let manager = ControllerManager(controllerProvider: { [controller] })
        let old = RecordingSink(), next = RecordingSink()
        let session = manager.begin(sink: old)
        session.transportReady()
        var replacement: ControllerSession?
        old.onState = { replacement = manager.begin(sink: next) }
        session.end()
        #expect(replacement?.isActive == true && next.arrivals.count == 1)
        #expect(controller.extendedGamepad?.valueChangedHandler != nil, "the new session's route stays")
        replacement?.end()
    }

    // MARK: Q2, R1 F1, R2-1: a rejected release is owed independently of a later report

    // R2 probe / QA release: the real BLE link deduplicates unchanged reports, so a rejected
    // release was never offered again and the host kept A held.
    @Test func rejectedReleaseThroughTheRealBLELinkIsRetriedWithoutAnotherChange() async throws {
        final class GATT: SteamControllerGATT {
            func writeFeature(_ bytes: [UInt8]) {}
            func readFeature() {}
            func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool { true }
        }
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        // Dedup is the link's: count what it publishes. The manager's own timed retry may
        // legitimately offer the owed release while these notifications are handled (a 10 ms
        // retry against a slower main queue), so offered frames are not the dedup oracle.
        var inputPublications = 0
        let link = SteamControllerBLELink(connectionID: 1, gatt: GATT(), now: 0) { event in
            let event = NativeSteamControllerEvent(event)
            if case .input = event { inputPublications += 1 }
            source.publish?(event)
        }
        func packet(_ a: Bool) -> [UInt8] { var value = [UInt8](repeating: 0, count: 45); if a { value[1] = 1 }; return value }
        link.notified(reportID: 0x45, payload: packet(false), now: 0)
        await drainMain()
        link.notified(reportID: 0x45, payload: packet(true), now: 0.001)
        await drainMain()
        #expect(sink.frames.last?.state.buttons == [.a])
        sink.stateResult = .blocked
        link.notified(reportID: 0x45, payload: packet(false), now: 0.002)
        await drainMain()
        #expect(session.owesNeutralization, "the rejected release is owed")
        #expect(inputPublications == 3)
        sink.stateResult = .accepted
        for i in 3..<10 { link.notified(reportID: 0x45, payload: packet(false), now: Double(i) / 1000) }
        await drainMain()
        #expect(inputPublications == 3, "the link deduplicated every unchanged report")
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.frames.last?.state.buttons.isEmpty == true, "the retry delivered the release")
        #expect(!session.owesNeutralization && sink.cleanupFailures == 0)
        session.end()
    }

    #if os(macOS)
    // The Mac HID reader deduplicates the same way; its unchanged reports do not settle it either.
    @Test func rejectedReleaseThroughTheRealMacReaderIsRetriedWithoutAnotherChange() async throws {
        let sink = RecordingSink()
        let shim = ReaderShim()
        let manager = ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam }, nativeSource: { publish in
            shim.reader = MacSteamControllerReader(canMonitorInput: { true }, publish: publish)
            return shim
        })
        session.transportReady()
        let reader = try #require(shim.reader)
        let interface = MacSteamControllerReader.Interface(id: 1, product: 0x1304, reopen: { kIOReturnSuccess },
                                                            write: { _, _ in kIOReturnSuccess }, readFeature: { nil })
        reader.matched(interface, status: kIOReturnSuccess, now: 0)
        func send(_ a: Bool, at now: TimeInterval) {
            var report = [UInt8](repeating: 0, count: 46); report[0] = 0x45; if a { report[2] = 1 }
            report.withUnsafeBufferPointer { reader.receive(id: 1, reportID: 0x45, bytes: $0, now: now) }
            MacSteamControllerReader.queue.sync {}
        }
        send(false, at: 1); await drainMain()
        send(true, at: 1.01); await drainMain()
        #expect(sink.frames.last?.state.buttons == [.a])
        sink.stateResult = .blocked
        send(false, at: 1.02); await drainMain()
        let offered = sink.offeredFrames.count
        sink.stateResult = .accepted
        for i in 3..<8 { send(false, at: 1 + Double(i) / 100) }
        await drainMain()
        #expect(sink.offeredFrames.count == offered, "the reader deduplicated every unchanged report")
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.frames.last?.state.buttons.isEmpty == true && !session.owesNeutralization)
        session.end()
    }
    #endif

    // R1 P1: GameController calls back only on change; the rejected generic release was dropped.
    @Test func rejectedGenericReleaseIsRetriedWithoutAnotherChange() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink)
        session.transportReady()
        press(pad.buttonA, 1, pad)
        #expect(sink.frames.last?.state.buttons == [.a])
        sink.stateResult = .blocked
        press(pad.buttonA, 0, pad)
        #expect(session.owesNeutralization)
        sink.stateResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.frames.last?.state.buttons.isEmpty == true && !session.owesNeutralization)
        #expect(sink.cleanupFailures == 0)
        session.end()
    }

    // QA native-rate-zero: a rejected terminal gyro zero while input flows had no debt and no retry.
    @Test func rejectedNativeRateZeroIsRetriedWithoutGameplayChanges() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        _ = session.feedback(slot: 0, .motionRate(.gyroscope, hz: 250))
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 3, y: 0, z: 0)]))
        await drainMain()
        sink.motionResult = .blocked
        #expect(session.feedback(slot: 0, .motionRate(.gyroscope, hz: 0)) == .accepted(.nativeSteam(connection: 1)))
        #expect(session.owesNeutralization)
        sink.motionResult = .accepted
        // Waits for the retry itself rather than a fixed deadline the main actor may miss.
        _ = await eventually { !session.owesNeutralization }
        #expect(sink.log.last == "zero-gyro 0" && !session.owesNeutralization)
        session.end()
    }

    // QA Q3: the motion gate cached the rejected ordinary zero, so no debt existed and the next
    // identical zero was deduplicated.
    @Test func rejectedOrdinaryGenericGyroZeroIsOwedAndRetried() async throws {
        let controller = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink)
        session.transportReady()
        // A GCMotion cannot be constructed here: present slot 0 as a motion controller.
        let (device, _) = try #require(manager.genericDevices[0])
        let motion = ControllerDevice(route: device.route, kind: device.kind, features: device.features.union(.motion), buttons: device.buttons)
        manager.genericDevices[0] = (motion, .complete(motion))
        var gate = MotionRateGate(); gate.setRate(.gyroscope, hz: 1000)
        manager.motionGates[0] = gate
        manager.deliverGenericMotion([.init(sensor: .gyroscope, x: 3, y: 0, z: 0)], index: 0, nowMs: 10)
        sink.motionResult = .blocked
        manager.deliverGenericMotion([.zero(.gyroscope)], index: 0, nowMs: 20)
        #expect(session.owesNeutralization, "a rejected terminal zero is owed")
        sink.motionResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.log.last == "zero-gyro 0" && !session.owesNeutralization)
        session.end()
    }

    // MARK: Q4, R1 F2–F3: every new obligation schedules its retry

    // R1 P2 / QA generic-removal: a rejected GameController removal while streaming was owed
    // but never retried.
    @Test func rejectedGenericRemovalWhileStreamingIsRetried() async throws {
        let controller = GCController.withExtendedGamepad()
        var connected = [controller]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink)
        session.transportReady()
        sink.stateResult = .blocked
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: controller)
        #expect(manager.stateOwed == [0])
        sink.stateResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(manager.stateOwed.isEmpty && sink.frames.last == .init(slot: 0, slots: 0, state: .neutral))
        session.end()
    }

    // R1 P3 / QA finished-retry: a settled retry stayed assigned and suppressed the next one.
    @Test func aFinishedRetryDoesNotSuppressALaterRemovalRetry() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (manager, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        sink.releaseResult = .blocked
        session.pause()
        sink.releaseResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(!session.owesNeutralization, "the pause debt settled; its retry finished")
        sink.stateResult = .blocked
        source.send(.removed(1))
        await drainMain()
        #expect(manager.stateOwed == [0])
        sink.stateResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(manager.stateOwed.isEmpty && sink.frames.last == .init(slot: 0, slots: 0, state: .neutral))
        #expect(sink.cleanupFailures == 0)
        session.end()
    }

    // A sink that never recovers is failed once within the bound, even while new rejections arrive.
    @Test func aStalledSinkFailsOnceWithinTheBoundDespiteNewRejections() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.03, 0.03, 0.03])
        let session = manager.begin(sink: sink)
        session.transportReady()
        sink.stateResult = .blocked
        for i in 0..<12 {                         // rejections keep arriving for longer than the bound
            press(pad.buttonA, Float(i % 2), pad)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(sink.cleanupFailures == 1, "failed once, within the bound of the first unsettled rejection")
        session.end()
    }

    // MARK: Q6: no state before an accepted arrival

    @Test func noGenericStateBeforeAnAcceptedArrivalAndABlockedArrivalIsRetried() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let sink = RecordingSink()
        sink.arrivalResult = .blocked
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink)
        session.transportReady()
        press(pad.buttonA, 1, pad)
        #expect(sink.offeredFrames.isEmpty, "no state before the arrival was accepted")
        sink.arrivalResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.arrivals.map(\.slots) == [1], "the retry attached it")
        #expect(sink.frames.map(\.state.buttons) == [[]], "the held A stays filtered: its current admitted state follows")
        press(pad.buttonA, 0, pad); press(pad.buttonA, 1, pad)
        #expect(sink.frames.last?.state.buttons == [.a] && sink.frames.last?.slots == 1)
        session.end()
    }

    @Test func anUnsupportedArrivalIsNotRetriedAndNeverEntersAMask() async throws {
        let refused = GCController.withExtendedGamepad(), other = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        sink.arrivalResults = [.unsupported]                  // only the first (slot 0) is refused
        let manager = ControllerManager(controllerProvider: { [refused, other] }, neutralizationRetryDelays: [0.01, 0.01])
        let session = manager.begin(sink: sink)
        session.transportReady()
        try await Task.sleep(for: .milliseconds(60))
        #expect(sink.arrivals.map(\.slot) == [1] && sink.arrivals.map(\.slots) == [2], "slot 0 is not in any mask")
        #expect(sink.offeredFrames.allSatisfy { $0.slot == 1 && $0.slots == 2 })
        #expect(session.attachment(slot: 0) == nil && session.feedback(slot: 0, .rumble(low: 1, high: 1)) == .unsupported)
        session.end()
    }

    @Test func aBlockedNativeArrivalIsRetriedWithoutAnotherReport() async throws {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        sink.arrivalResult = .blocked
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        #expect(sink.offeredFrames.isEmpty)
        sink.arrivalResult = .accepted
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.arrivals.count == 1 && source.resumes.count == 1, "attached; the stale report waits for a baseline")
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(sink.frames.last?.state.buttons == [.a])
        session.end()
    }

    // MARK: Q7: feedback is truthful about local admission

    @Test func feedbackRejectsUnsupportedAndInvalidRequestsAndStopsApplyWhilePaused() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        source.send(.connected(2, .init(transport: .bluetooth)))
        source.send(.input(2, steamButtonReport(pressed: false)))
        await drainMain()
        let usb = 0, ble = 1
        #expect(session.feedback(slot: usb, .steamSettings(command: 0x87, triples: [20, 1, 0])) == .unsupported, "USB/Puck have no settings relay")
        #expect(session.feedback(slot: ble, .steamSettings(command: 0x87, triples: [])) == .invalid, "an empty setValues")
        #expect(session.feedback(slot: ble, .steamSettings(command: 0x42, triples: [20, 1, 0])) == .invalid)
        #expect(session.feedback(slot: ble, .steamSettings(command: 0x87, triples: [20, 1])) == .invalid)
        #expect(session.feedback(slot: ble, .steamSettings(command: 0x87, triples: [20, 1, 0])) == .accepted(.nativeSteam(connection: 2)))
        #expect(session.feedback(slot: usb, .steamHaptic([0x80])) == .invalid, "wrong length")
        #expect(session.feedback(slot: usb, .steamHaptic([0x99, 0, 0, 0])) == .invalid, "unknown id")
        #expect(source.settings == [0x87] && source.haptics.isEmpty, "only valid requests reach the source")
        session.pause()
        let pulse: [UInt8] = [SteamHapticReport.pulse, 0, 1, 0, 0, 0, 2, 0]
        let stop: [UInt8] = [SteamHapticReport.pulse, 0, 0, 0, 0, 0, 0, 0]
        let before = source.haptics.count
        #expect(session.feedback(slot: usb, .steamHaptic(pulse)) == .paused)
        #expect(session.feedback(slot: usb, .steamHaptic(stop)) == .accepted(.nativeSteam(connection: 1)), "a stop still applies")
        #expect(source.haptics.suffix(from: before) == [stop])
        session.end()
    }

    // MARK: Q8: a scoped attachment identity

    @Test func feedbackToADepartedAttachmentIsRejectedAfterTheSlotIsReused() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let (_, session) = nativeSession(sink, source)
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        let first = session.attachment(slot: 0)
        #expect(first != nil)
        source.send(.removed(1))
        source.send(.connected(2, .init(transport: .usb)))   // an indistinguishable controller takes slot 0
        source.send(.input(2, steamButtonReport(pressed: false)))
        await drainMain()
        let second = session.attachment(slot: 0)
        #expect(second != nil && second != first)
        #expect(session.feedback(to: first!, .rumble(low: 9, high: 9)) == .detached)
        #expect(source.rumbles.isEmpty, "the stale request never reached the new occupant")
        #expect(session.feedback(to: second!, .rumble(low: 9, high: 9)) == .accepted(.nativeSteam(connection: 2)))
        session.end()
        #expect(session.feedback(to: second!, .rumble(low: 0, high: 0)) == .ended && session.attachment(slot: 0) == nil)
    }
}

#if os(macOS)
/// The real Mac HID reader as a session's source, without opening IOHIDManager: `start` is the
/// one call not forwarded. The reader is never started, so its stop completes after restoring.
private final class ReaderShim: NativeSteamControllerSource, @unchecked Sendable {
    var reader: MacSteamControllerReader?
    func start() {}
    func stop(completion: @escaping @Sendable () -> Void) { reader?.stop(completion: completion) }
    func rumble(id: UInt64, low: UInt16, high: UInt16) { reader?.rumble(id: id, low: low, high: high) }
    func haptic(id: UInt64, report: [UInt8]) { reader?.haptic(id: id, report: report) }
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) { reader?.hostSettings(id: id, command: command, triples: triples) }
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) { reader?.setMotionRate(id: id, sensor: sensor, hz: hz) }
    func resumeInput(epoch: UInt64) { reader?.resumeInput(epoch: epoch) }
}
#endif
