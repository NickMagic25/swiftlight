import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers

/// Actual manager/session/public callback transaction; scripted HapticOutput only.
@Suite(.serialized) @MainActor struct QARepair1HapticOwnershipTests {
    @Test(arguments: [false, true])
    func olderFeedbackCannotStopTheNewRightEffectAfterPauseResume(inCallback: Bool) throws {
        let lab = OutputLab(rejecting: [])
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all, .leftHandle, .rightHandle]))
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in lab.make(locality) }
        let session = manager.begin(sink: RecordingSink())
        var reacted = false
        var nestedResult: ControllerFeedbackResult?
        var newRight: FakeOutput.Effect?
        func newerFeedback() {
            session.pause()
            session.resume()
            nestedResult = session.feedback(slot: 0, .rumble(low: 0, high: 0x6000))
            newRight = lab.outputs.last(where: { $0.locality == .rightHandle })?.effects.last
            print("QA newer feedback: callback=\(inCallback) result=\(String(describing: nestedResult)) newRightStopped=\(String(describing: newRight?.stopped))")
        }
        if inCallback {
            manager.onEvent = { event in
                guard case .hapticsRoute = event, !reacted else { return }
                reacted = true
                newerFeedback()
            }
        }
        #expect(session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000)) == .accepted(.gameController))
        if !inCallback { newerFeedback() }
        let acceptedRight = try #require(newRight)
        print("QA older feedback returned: callback=\(inCallback) active=\(session.isActive) paused=\(manager.paused) newRightStopped=\(acceptedRight.stopped) plays=\(lab.plays) engineStops=\(lab.outputs.map(\.stopped))")
        #expect(nestedResult == .accepted(.gameController), "new phase accepts its requested right effect")
        #expect(!manager.paused && session.isActive)
        #expect(!acceptedRight.stopped, "the retired outer operation must not stop newer accepted right feedback")
        session.end()
        #expect(acceptedRight.stopped, "positive cleanup control: explicit end stops that accepted effect")
    }

    @Test(arguments: [false, true])
    func olderThrowCannotDiscardTheEngineOfNewFeedback(throwFromPlay: Bool) throws {
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all]))
        let manager = ControllerManager(controllerProvider: { [view] })
        var outputs: [QAR1ThrowingOutput] = []
        manager.hapticOutputs = { _, _ in
            let output = QAR1ThrowingOutput(); outputs.append(output); return output
        }
        let session = manager.begin(sink: RecordingSink())
        var nestedResult: ControllerFeedbackResult?
        var newer: QAR1ThrowingOutput?
        var factoryArmed = true
        manager.hapticOutputs = { _, _ in
            let output = QAR1ThrowingOutput(); outputs.append(output)
            if factoryArmed {
                factoryArmed = false
                let reenter: () throws -> Void = {
                    session.pause(); session.resume()
                    nestedResult = session.feedback(slot: 0, .rumble(low: 0x4000, high: 0))
                    newer = outputs.last
                    print("QA nested before old throw: play=\(throwFromPlay) result=\(String(describing: nestedResult)) engineStopped=\(String(describing: newer?.stopped))")
                    throw NSError(domain: "QA.injected", code: -4810)
                }
                if throwFromPlay { output.playHook = reenter } else { output.startHook = reenter }
            }
            return output
        }
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        let newEngine = try #require(newer)
        print("QA old throw returned: play=\(throwFromPlay) newEngineStopped=\(newEngine.stopped) plays=\(newEngine.effects.count) allStops=\(outputs.map(\.stopped))")
        #expect(nestedResult == .accepted(.gameController))
        #expect(newEngine.effects.count == 1)
        #expect(!newEngine.stopped, "old catch must not discard the new owner's engine at the same slot/locality")
        session.end()
        #expect(newEngine.stopped)
    }
}

@MainActor final class QAR1ThrowingOutput: HapticOutput {
    final class Effect: HapticEffect { var stopped = false; func stop() { stopped = true } }
    var stopped = false
    var effects: [Effect] = []
    var startHook: (() throws -> Void)?
    var playHook: (() throws -> Void)?
    func start() throws { let callback = startHook; startHook = nil; try callback?() }
    func stop() { stopped = true }
    func play(_ route: HapticRoute, intensity: Float, sharpness: Float) throws -> any HapticEffect {
        let callback = playHook; playHook = nil; try callback?()
        let effect = Effect(); effects.append(effect); return effect
    }
}
