import GameController
import Foundation
import CoreHaptics
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

@MainActor private final class ThrowingReentryOutput: HapticOutput {
    let site: Int
    var hook: (() -> Void)?
    init(site: Int) { self.site = site }
    func start() throws { if site == 0 { try invokeAndThrow() } }
    func stop() {}
    func play(_ route: HapticRoute, intensity: Float, sharpness: Float) throws -> any HapticEffect {
        try invokeAndThrow()
    }
    private func invokeAndThrow() throws -> Never {
        let action = hook; hook = nil; action?()
        throw NSError(domain: "R2-scripted-output", code: -4810)
    }
}

@Suite(.serialized) @MainActor struct R2RepairContinuationTests {
    // mode 0: unchanged-owner control; 1: accepted work after pause+resume.
    @Test(arguments: [0, 1])
    func anOlderOperationDoesNotStopTheNewOwnersRightHandle(mode: Int) {
        let oldLab = OutputLab(rejecting: [])
        let nextLab = OutputLab(rejecting: [])
        let oldHaptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle])
        let nextHaptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle])
        let old = XboxView(share: false, haptics: oldHaptics)
        let next = XboxView(share: false, haptics: nextHaptics)
        var connected: [GCController] = [old]
        let manager = ControllerManager(controllerProvider: { connected })
        manager.hapticOutputs = { haptics, locality in
            haptics === oldHaptics ? oldLab.make(locality) : nextLab.make(locality)
        }
        let first = manager.begin(sink: RecordingSink())
        var current = first
        var reacted = false
        manager.onEvent = { event in
            guard mode != 0, case .hapticsRoute = event, !reacted else { return }
            reacted = true
            if mode == 1 {
                first.pause()
                first.resume()
            } else {
                connected = [next]
                current = manager.begin(sink: RecordingSink())
            }
            // New current-owner work occurs before the older call returns.
            #expect(current.feedback(slot: 0, .rumble(low: 0, high: 0x4000)) == .accepted(.gameController))
        }
        _ = first.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        let liveLab = mode == 2 ? nextLab : oldLab
        let rights = liveLab.outputs.filter { $0.locality == .rightHandle }.flatMap(\.effects)
        print("R2 repair continuation mode=\(mode) currentRightEffects=\(rights.count) stopped=\(rights.map(\.stopped)) currentPaused=\(manager.paused)")
        #expect(rights.count == 1)
        #expect(rights.map(\.stopped) == [false],
                "an old operation must not stop a later owner's accepted effect")
        current.end()
    }

    @Test func aControllersRouteHintDoesNotSkipAnotherLocalitysWorkingRoute() {
        let left = OutputLab(rejecting: [.patternPlayer])
        let right = OutputLab(rejecting: [.eventPlayer, .patternData])
        let haptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle])
        let view = XboxView(share: false, haptics: haptics)
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in locality == .leftHandle ? left.make(locality) : right.make(locality) }
        let session = manager.begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        print("R2 locality hint leftAttempts=\(left.attempts.map(\.route)) rightAttempts=\(right.attempts.map(\.route)) rightPlays=\(right.plays.map(\.route))")
        #expect(left.plays.map(\.route) == [.eventPlayer])
        #expect(right.plays.map(\.route) == [.patternPlayer],
                "a hint is not evidence that an untried route fails for another locality")
        #expect(right.attempts.contains { $0.route == .patternPlayer })
        session.end()
    }

    @Test(arguments: [0, 1])
    func anOlderThrowCannotDiscardTheNewOwnersCachedEngine(site: Int) {
        let lab = OutputLab(rejecting: [])
        let view = XboxView(share: false, haptics: FakeHaptics([.default, .all, .leftHandle, .rightHandle]))
        let manager = ControllerManager(controllerProvider: { [view] })
        let trap = ThrowingReentryOutput(site: site)
        var first = true
        manager.hapticOutputs = { _, locality in
            if first { first = false; return trap }
            return lab.make(locality)
        }
        let session = manager.begin(sink: RecordingSink())
        trap.hook = {
            session.pause(); session.resume()
            #expect(session.feedback(slot: 0, .rumble(low: 0x4000, high: 0)) == .accepted(.gameController))
        }
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        print("R2 throwing continuation site=\(site) newEngineCount=\(lab.outputs.count) stopped=\(lab.outputs.map(\.stopped)) plays=\(lab.plays.count)")
        #expect(lab.plays.count == 1)
        #expect(lab.outputs.map(\.stopped) == [false],
                "the old catch must not evict and stop a newer phase's cached engine")
        session.end()
    }
}
