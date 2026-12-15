import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Scratch-only independent lifecycle assertions. These use the actual manager/session,
/// public onEvent callbacks, and scripted outputs; no CoreHaptics engine is constructed.
@Suite(.serialized) @MainActor struct QAHapticReentrancyTests {
    @Test(arguments: [false, true])
    func endingFromTheFirstPublicRouteEventLeavesNoActuatorRunning(twoHandles: Bool) {
        let localities: Set<GCHapticsLocality> = twoHandles
            ? [.default, .all, .handles, .leftHandle, .rightHandle] : [.default, .all]
        let view = XboxView(share: false, haptics: FakeHaptics(localities))
        let lab = OutputLab(rejecting: [])
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in lab.make(locality) }
        let session = manager.begin(sink: RecordingSink())
        var callbackCount = 0
        var outputsAtEnd = -1
        manager.onEvent = { event in
            guard case .hapticsRoute = event, callbackCount == 0 else { return }
            callbackCount += 1
            session.end()
            outputsAtEnd = lab.outputs.count
            print("QA route callback end: handles=\(twoHandles) quiescent=\(session.isQuiescent) outputs=\(outputsAtEnd)")
        }
        let result = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        let running = lab.outputs.flatMap(\.effects).filter { !$0.stopped }.count
        print("QA route returned: handles=\(twoHandles) result=\(result) quiescent=\(session.isQuiescent) outputs=\(lab.made) running=\(running) stops=\(lab.outputs.map(\.stopped)) plays=\(lab.plays)")
        #expect(callbackCount == 1)
        #expect(session.isQuiescent)
        #expect(lab.made == outputsAtEnd, "no actuator is created after the ended session is quiescent")
        #expect(running == 0, "every accepted effect is stopped at end")
        #expect(lab.outputs.allSatisfy { $0.stopped })
    }

    @Test func endingFromThePublicFailureEventDoesNotStartAFallbackAfterQuiescence() {
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all]))
        let lab = OutputLab(rejecting: [.patternPlayer])
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in lab.make(locality) }
        let session = manager.begin(sink: RecordingSink())
        var failed = 0
        manager.onEvent = { event in
            guard case .hapticsFailed = event, failed == 0 else { return }
            failed += 1
            session.end()
            print("QA failure callback end: quiescent=\(session.isQuiescent) outputs=\(lab.made)")
        }
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        print("QA failure returned: quiescent=\(session.isQuiescent) outputs=\(lab.made) plays=\(lab.plays) stops=\(lab.outputs.map(\.stopped))")
        #expect(failed == 1)
        #expect(session.isQuiescent)
        #expect(lab.made == 1, "the fallback must not create a fresh engine after public end")
        #expect(lab.plays.isEmpty, "the rejected first route produces no accepted effect; end admits no later one")
        #expect(lab.outputs.allSatisfy { $0.stopped })
    }

    @Test(arguments: [false, true])
    func aFactoryThatEndsOrPausesBeforeReturningCannotStartANewEffect(end: Bool) {
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all]))
        let lab = OutputLab(rejecting: [])
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: RecordingSink())
        manager.hapticOutputs = { _, locality in
            if end { session.end() } else { session.pause() }
            return lab.make(locality)
        }
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        print("QA factory returned: end=\(end) quiescent=\(session.isQuiescent) plays=\(lab.plays) stops=\(lab.outputs.map(\.stopped))")
        #expect(lab.plays.isEmpty, "the factory returned after admission closed")
        #expect(lab.outputs.allSatisfy { $0.stopped })
        session.end()
    }
}

@MainActor final class QATrigger: AdaptiveTriggerOutput {
    var effects: [AdaptiveTriggerEffect] = []
    var once: (() -> Void)?
    func apply(_ effect: AdaptiveTriggerEffect) {
        effects.append(effect)
        let callback = once; once = nil; callback?()
    }
}

@Suite(.serialized) @MainActor struct QAAdaptiveReentrancyTests {
    @Test(arguments: [false, true])
    func aLeftSetterThatEndsOrPausesLeavesBothTriggersOff(end: Bool) {
        let view = DualSenseView()
        let left = QATrigger(), right = QATrigger()
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.triggerOutputs = { _ in (left, right) }
        let session = manager.begin(sink: RecordingSink())
        left.once = { if end { session.end() } else { session.pause() } }
        let weapon = AdaptiveTriggerEffect.weapon(start: 0.25, end: 0.75, strength: 0.5)
        let result = session.feedback(slot: 0, .adaptiveTriggers(left: weapon, right: weapon))
        print("QA trigger returned: end=\(end) quiescent=\(session.isQuiescent) result=\(result) left=\(left.effects) right=\(right.effects)")
        #expect(left.effects.last == .off, "the accepted left effect owes cleanup when its setter ends or pauses")
        #expect(right.effects.allSatisfy { $0 == .off }, "the right trigger cannot start after admission closes")
        session.end()
    }

    @Test func normalMalformedPartialOffPauseAndEndControls() {
        let view = DualSenseView()
        let left = QATrigger(), right = QATrigger()
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.triggerOutputs = { _ in (left, right) }
        let session = manager.begin(sink: RecordingSink())
        let weapon = AdaptiveTriggerEffect.weapon(start: 0.25, end: 0.75, strength: 0.5)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: weapon, right: .feedback(strengths: [1]))) == .invalid)
        #expect(left.effects.isEmpty && right.effects.isEmpty)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: weapon, right: nil)) == .accepted(.gameController))
        #expect(left.effects == [weapon] && right.effects.isEmpty)
        session.pause()
        #expect(left.effects == [weapon, .off] && right.effects == [.off])
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: weapon, right: nil)) == .paused)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: nil, right: .off)) == .accepted(.gameController))
        #expect(right.effects == [.off, .off])
        session.resume()
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: nil, right: weapon)) == .accepted(.gameController))
        session.end()
        #expect(left.effects.last == .off && right.effects.last == .off)
        #expect(session.isQuiescent)
    }
}
