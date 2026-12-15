import CoreHaptics
import GameController
import Testing
@testable import MoonlightAppleControllers

/// Independent review probes; requires existing XboxView, FakeHaptics, OutputLab,
/// and RecordingSink fixtures in the package test target. Authored, not executed here.
@Suite(.serialized) @MainActor struct R2HapticCallbackTests {
    /// 0 pause, 1 end, 2 replacement by another controller/session at the same slot.
    @Test(arguments: [0, 1, 2])
    func aRouteNotificationCannotStartAnotherHandleAfterItsOwnerRetires(mode: Int) {
        let lab = OutputLab(rejecting: [])
        let nextLab = OutputLab(rejecting: [])
        let haptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle])
        let nextHaptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle])
        let controller = XboxView(share: false, haptics: haptics)
        let nextController = XboxView(share: false, haptics: nextHaptics)
        var connected: [GCController] = [controller]
        let manager = ControllerManager(controllerProvider: { connected })
        manager.hapticOutputs = { owner, locality in
            owner === haptics ? lab.make(locality) : nextLab.make(locality)
        }
        let session = manager.begin(sink: RecordingSink())
        var replacement: ControllerSession?
        var reacted = false
        manager.onEvent = { event in
            guard case .hapticsRoute = event, !reacted else { return }
            reacted = true
            switch mode {
            case 0: session.pause()
            case 1: session.end()
            default:
                connected = [nextController]
                replacement = manager.begin(sink: RecordingSink())
            }
        }
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        #expect(reacted)
        #expect(lab.outputs.flatMap(\.effects).allSatisfy { $0.stopped },
                "no actuator may start after the callback's pause/end cleanup")
        #expect(lab.plays.map(\.locality) == [.leftHandle],
                "the right handle is later work from the retired feedback operation")
        if mode == 2 {
            manager.onEvent = nil
            _ = replacement?.feedback(slot: 0, .rumble(low: 0, high: 0x4000))
            #expect(nextLab.plays.map(\.locality) == [.rightHandle],
                    "the replacement gets its own actuator engine")
            #expect(lab.plays.map(\.locality) == [.leftHandle],
                    "no cached old-controller engine may serve the replacement")
        }
        session.end()
        replacement?.end()
    }

    @Test(arguments: [false, true])
    func aFailureNotificationPausingOrEndingTheSessionCannotStartAFallback(end: Bool) {
        let lab = OutputLab(rejecting: [.patternPlayer])
        let haptics = FakeHaptics([.default, .all])
        let controller = XboxView(share: false, haptics: haptics)
        let manager = ControllerManager(controllerProvider: { [controller] })
        manager.hapticOutputs = { _, locality in lab.make(locality) }
        let session = manager.begin(sink: RecordingSink())
        var reacted = false
        manager.onEvent = { event in
            guard case .hapticsFailed = event, !reacted else { return }
            reacted = true
            if end { session.end() } else { session.pause() }
        }
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(reacted)
        #expect(end ? session.isQuiescent : manager.paused)
        #expect(lab.made == 1 && lab.plays.isEmpty,
                "retired feedback must not create or play a fallback engine")
        #expect(lab.outputs.flatMap(\.effects).allSatisfy { $0.stopped })
        session.end()
    }

    @Test func exhaustingOneLocalityDoesNotSuppressAnIndependentWorkingHandle() {
        let left = OutputLab(rejecting: Set(HapticRoute.allCases))
        let right = OutputLab(rejecting: [])
        let haptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle])
        let controller = XboxView(share: false, haptics: haptics)
        let manager = ControllerManager(controllerProvider: { [controller] })
        manager.hapticOutputs = { _, locality in
            locality == .leftHandle ? left.make(locality) : right.make(locality)
        }
        let session = manager.begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        #expect(left.made == 3, "failed locality still has bounded attempts")
        #expect(right.plays.map(\.locality) == [.rightHandle],
                "one locality's rejection does not establish failure of another engine")
        session.end()
    }

    @Test func failingTriggerRoutesDoNotDisableTheControllersWorkingHandles() {
        let trigger = OutputLab(rejecting: Set(HapticRoute.allCases))
        let handles = OutputLab(rejecting: [])
        let haptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle, .leftTrigger, .rightTrigger])
        let controller = XboxView(share: false, haptics: haptics)
        let manager = ControllerManager(controllerProvider: { [controller] })
        manager.hapticOutputs = { _, locality in
            locality == .leftTrigger ? trigger.make(locality) : handles.make(locality)
        }
        let session = manager.begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .triggerRumble(left: 0x8000, right: 0))
        #expect(trigger.made == 3)
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        #expect(handles.plays.map(\.locality) == [.leftHandle, .rightHandle],
                "trigger-locality failure must not disable independent handle engines")
        session.end()
    }

    @Test func anExhaustedControllerCannotPoisonANewControllerAcrossInactiveSessions() {
        let oldLab = OutputLab(rejecting: Set(HapticRoute.allCases))
        let nextLab = OutputLab(rejecting: [])
        let oldHaptics = FakeHaptics([.default, .all])
        let nextHaptics = FakeHaptics([.default, .all])
        let oldController = XboxView(share: false, haptics: oldHaptics)
        let nextController = XboxView(share: false, haptics: nextHaptics)
        var connected: [GCController] = [oldController]
        let manager = ControllerManager(controllerProvider: { connected })
        manager.hapticOutputs = { owner, locality in
            owner === oldHaptics ? oldLab.make(locality) : nextLab.make(locality)
        }
        let first = manager.begin(sink: RecordingSink())
        _ = first.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(oldLab.made == 3)
        first.end()
        // No stream or local handler owns observation now. A changes to B while inactive.
        connected = [nextController]
        let next = manager.begin(sink: RecordingSink())
        _ = next.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(nextLab.plays.map(\.locality) == [.default],
                "a new physical controller must not inherit another controller's exhaustion")
        next.end()
    }
}
