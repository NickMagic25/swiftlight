// Adapted from QA's repair1 probe (qa-repair1-evidence/touch/.../QARepair1DepartureOwnershipTests.swift,
// SHA-256 4a04407197f679c81660b2b9ef3a32d40c7246279091dccff40f0e65f4722aef), which is run unchanged
// in an isolated serial lane. Two changes, so the shared parallel target is deterministic:
// - the reuse case finds the new attachment's slot instead of assuming slot 0: a slot that still
//   owes a departed contact's end is no longer reused (repair2);
// - the exhaustion case's exact offer count (4, and none later) is asserted when
//   CONTROLLER_TESTS_SERIAL=1, which scripts/validate-controller-package.sh sets for its serial
//   lane. In a parallel run other suites' global controller notifications refresh this manager,
//   and a refresh legitimately offers owed ends again, so there only `>= 4` is asserted. Its one
//   failure report, retained debt and final phases are asserted in both.
import Foundation
import GameController
import Testing
import MoonlightAppleControllers
import MoonlightControllerCore

@Suite(.serialized) @MainActor struct QARepair1DepartureOwnershipTests {
    private func report(_ view: DualSenseView, down: Bool) {
        let surface = view.pad.surfaces[0]
        surface.state = down ? (surface.state == .up ? .down : .moving) : .up
        surface.position.setValueForXAxis(0, yAxis: 0)
        view.pad.valueChangedHandler?(view.pad, surface)
    }

    @Test(arguments: [false, true])
    func acceptedRemovalDoesNotEraseAutomaticTouchDebtAndExhaustionIsBounded(exhaust: Bool) async throws {
        let view = DualSenseView(), views = R1TouchViews(); views.controllers = [view]
        let sink = R1TouchSink()
        let manager = ControllerManager(controllerProvider: { views.controllers }, neutralizationRetryDelays: [0.005, 0.005, 0.005])
        let session = manager.begin(sink: sink)
        report(view, down: true)
        sink.refuseEnds = true
        views.controllers = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(sink.states.last?.1 == 0 && session.owesNeutralization)
        if !exhaust { sink.refuseEnds = false }
        // The retry's outcome, not a fixed deadline: the accepted end, or the exhausted retry's
        // one failure report. Its exact offers, report and debt are asserted below.
        _ = await eventually { exhaust ? sink.failures > 0 : sink.touches.count > 1 }
        print("QA r1 automatic exhaust=\(exhaust) endOffers=\(sink.offers.filter { $0.1.phase == .ended }.count) accepted=\(sink.touches.map { $0.1.phase }) failures=\(sink.failures) owed=\(session.owesNeutralization)")
        if exhaust {
            let exact = ProcessInfo.processInfo.environment["CONTROLLER_TESTS_SERIAL"] == "1"
            let offered = sink.offers.filter { $0.1.phase == .ended }.count
            #expect(exact ? offered == 4 : offered >= 4, "initial offer plus exactly three scheduled retries")
            #expect(sink.failures == 1 && session.owesNeutralization)
            try await Task.sleep(for: .milliseconds(40))
            #expect(sink.failures == 1)
            if exact { #expect(sink.offers.filter { $0.1.phase == .ended }.count == 4, "no later offers") }
            sink.refuseEnds = false; _ = session.retryOwedNeutralization()
        }
        #expect(sink.touches.map { $0.1.phase } == [.began, .ended])
        #expect(!session.owesNeutralization)
        if !exhaust { #expect(sink.failures == 0) }
        session.end()
        #expect(sink.touches.count == 2)
    }

    @Test(arguments: [false, true])
    func anAcceptedRetriedEndCanEndOrReplaceItsOwnerWithoutLeakingToNewClient(replace: Bool) async throws {
        let view = DualSenseView(), views = R1TouchViews(); views.controllers = [view]
        let sink = R1TouchSink(), nextSink = R1TouchSink()
        let manager = ControllerManager(controllerProvider: { views.controllers }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
        let session = manager.begin(sink: sink)
        report(view, down: true)
        sink.refuseEnds = true; views.controllers = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        sink.refuseEnds = false
        var next: ControllerSession?
        sink.onEnd = {
            if replace {
                views.controllers = [DualSenseView()]
                next = manager.begin(sink: nextSink)
            } else { session.end() }
        }
        _ = session.retryOwedNeutralization()
        try await Task.sleep(for: .milliseconds(80))
        print("QA r1 reentry replace=\(replace) old=\(sink.touches.map { $0.1.phase }) next=\(nextSink.touches.count) oldFailure=\(sink.failures) nextFailure=\(nextSink.failures)")
        #expect(sink.touches.map { $0.1.phase } == [.began, .ended])
        #expect(nextSink.touches.isEmpty && nextSink.failures == 0 && sink.failures == 0)
        #expect(!session.isActive && session.isQuiescent)
        next?.end(); session.end()
    }

    @Test func aRetriedOldEndCannotCancelTheNewAttachmentAtTheSameSlot() throws {
        let old = DualSenseView(), current = DualSenseView(), views = R1TouchViews(); views.controllers = [old]
        let sink = R1TouchSink()
        let manager = ControllerManager(controllerProvider: { views.controllers }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let retired = try #require(session.attachment(slot: 0))
        report(old, down: true)
        sink.refuseEnds = true
        views.controllers = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: old)
        #expect(session.owesNeutralization && sink.states.last?.1 == 0)
        views.controllers = [current]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: current)
        let slot = try #require((0..<4).first { session.attachment(slot: $0) != nil })
        let active = try #require(session.attachment(slot: slot))
        #expect(active != retired)
        #expect(session.feedback(to: retired, .rumble(low: 0, high: 0)) == .detached)
        report(current, down: true)
        #expect(sink.live[UInt8(slot)] == [0], "the current attachment's first fresh contact was accepted")
        let marker = sink.log.count
        sink.refuseEnds = false
        _ = session.retryOwedNeutralization()
        report(current, down: true) // unchanged current contact: package should still agree with sink
        print("QA r1 reuse arrivals=\(sink.arrivals) postRetry=\(Array(sink.log.dropFirst(marker))) slot=\(slot) live=\(sink.live[UInt8(slot)] ?? []) owed=\(session.owesNeutralization) accepted=\(sink.touches.map { $0.1.phase })")
        #expect(sink.live[UInt8(slot)] == [0], "an old attachment's retried end must not cancel the new attachment's current contact")
        #expect(session.attachment(slot: slot) == active)
        session.end()
    }
}

@MainActor private final class R1TouchViews { var controllers: [GCController] = [] }
@MainActor private final class R1TouchSink: ControllerSink {
    var refuseEnds = false
    var offers: [(UInt8, ControllerTouch)] = [], touches: [(UInt8, ControllerTouch)] = []
    var states: [(UInt8, UInt16)] = [], arrivals: [UInt8] = [], live: [UInt8: Set<UInt32>] = [:]
    var log: [String] = [], failures = 0
    var onEnd: (() -> Void)?
    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        arrivals.append(slot); live[slot] = []; log.append("arrival\(slot)"); return .accepted
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        states.append((slot, slots)); log.append("state\(slot):mask\(slots)")
        if slots & (1 << slot) == 0 { live[slot] = [] }
        return .accepted
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        offers.append((slot, touch))
        let result: ControllerDelivery = touch.phase == .ended && refuseEnds ? .blocked : .accepted
        log.append("touch\(slot):\(touch.finger):\(touch.phase):\(result)")
        if result.isAccepted {
            touches.append((slot, touch))
            if touch.phase == .ended { live[slot, default: []].remove(touch.finger) }
            else { live[slot, default: []].insert(touch.finger) }
        }
        if touch.phase == .ended, let hook = onEnd { onEnd = nil; hook() }
        return result
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery { .accepted }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
    func releaseHeldInput() -> ControllerDelivery { live.values.allSatisfy(\.isEmpty) ? .accepted : .blocked }
    func inputCleanupFailed() { failures += 1 }
}
