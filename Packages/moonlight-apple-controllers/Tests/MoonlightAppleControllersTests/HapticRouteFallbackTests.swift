import CoreHaptics
import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// GameController haptics can refuse one CoreHaptics delivery while accepting another. On
/// macOS 27.2.1 with an Xbox Series controller over Bluetooth, `gamecontrollerd` rejected the
/// event array sent for a looping pattern player and closed the connection; every later start
/// on that engine failed with `CHHapticErrorCodeServerInitFailed` (-4810). These tests drive
/// the manager through scripted actuator engines that fail the way that log shows; they do not
/// show which route any real controller or OS accepts.
@Suite(.serialized) @MainActor struct HapticRouteFallbackTests {
    static let serverInitFailed = -4810

    private func streaming(_ lab: OutputLab, localities: Set<GCHapticsLocality> = [.default, .all])
        -> (ControllerManager, ControllerSession, Recorder) {
        let haptics = FakeHaptics(localities)
        let view = XboxView(share: false, haptics: haptics)
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in lab.make(locality) }
        let events = Recorder()
        manager.onEvent = { event in
            switch event {
            case .hapticsFailed, .hapticsRoute: events.events.append(event)
            default: break
            }
        }
        return (manager, manager.begin(sink: RecordingSink()), events)
    }

    @Test func aRejectedPatternPlayerFallsBackOnAFreshEngineAndTheWorkingRouteIsKept() {
        let lab = OutputLab(rejecting: [.patternPlayer])
        let (_, session, events) = streaming(lab)
        #expect(session.feedback(slot: 0, .rumble(low: 0x8000, high: 0)) == .accepted(.gameController))
        #expect(lab.made == 2, "the broken engine is not reused for the next route")
        #expect(lab.outputs[0].stopped, "the broken engine is released")
        #expect(lab.plays.map(\.route) == [.eventPlayer])
        #expect(events.events == [.hapticsFailed(slot: 0, route: .patternPlayer, code: Self.serverInitFailed),
                                  .hapticsRoute(slot: 0, .eventPlayer)])

        #expect(session.feedback(slot: 0, .rumble(low: 0xFFFF, high: 0)) == .accepted(.gameController))
        #expect(lab.made == 2, "the working engine is reused")
        #expect(lab.attempts.map(\.route) == [.patternPlayer, .eventPlayer, .eventPlayer],
                "the refused route is not retried for this controller")
        #expect(events.events.count == 2, "an unchanged working route reports nothing more")
        session.end()
    }

    @Test func theEventPlayerRefusedTooFallsBackToPatternData() {
        let lab = OutputLab(rejecting: [.patternPlayer, .eventPlayer])
        let (_, session, events) = streaming(lab)
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        #expect(lab.plays.map(\.route) == [.patternData])
        #expect(lab.made == 3)
        #expect(events.events.last == .hapticsRoute(slot: 0, .patternData))
        _ = session.feedback(slot: 0, .rumble(low: 0, high: 0))
        #expect(lab.outputs[2].effects.map(\.stopped) == [true], "a stop ends the pattern-data effect")
        session.end()
    }

    /// The defect independent of the OS fault: a cached engine that stopped starting stayed in
    /// the cache, so every later effect failed silently until the controller reattached.
    @Test func aCachedEngineThatNoLongerStartsIsReplacedOnTheSameRoute() {
        let lab = OutputLab(rejecting: [])
        let (_, session, events) = streaming(lab)
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(lab.made == 1)
        lab.outputs[0].dead = true
        _ = session.feedback(slot: 0, .rumble(low: 0x9000, high: 0))
        #expect(lab.made == 2, "a fresh engine replaces the dead one")
        #expect(lab.plays.map(\.route) == [.patternPlayer, .patternPlayer], "the working route is kept")
        #expect(events.events == [.hapticsRoute(slot: 0, .patternPlayer)],
                "a stale engine is not reported as a route failure")
        session.end()
    }

    @Test func whenEveryRouteFailsTheSlotStopsTryingUntilTheControllerReattaches() {
        let lab = OutputLab(rejecting: Set(HapticRoute.allCases))
        let (manager, session, events) = streaming(lab)
        #expect(session.feedback(slot: 0, .rumble(low: 0x8000, high: 0)) == .accepted(.gameController))
        #expect(lab.made == 3, "one fresh engine per route, no more")
        #expect(events.events == HapticRoute.allCases.map { .hapticsFailed(slot: 0, route: $0, code: Self.serverInitFailed) })
        _ = session.feedback(slot: 0, .rumble(low: 0xFFFF, high: 0xFFFF))
        #expect(lab.made == 3, "an exhausted slot does not keep asking the daemon")
        session.end()

        let again = manager.begin(sink: RecordingSink())
        _ = again.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(lab.made == 3, "the same attachment stays exhausted across sessions")
        again.end()
    }

    @Test func eachHandleKeepsItsOwnEngineAndTheRouteIsSharedByTheController() {
        let lab = OutputLab(rejecting: [.patternPlayer])
        let (_, session, _) = streaming(lab, localities: [.default, .all, .handles, .leftHandle, .rightHandle])
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0x4000))
        #expect(lab.plays.map(\.locality) == [.leftHandle, .rightHandle])
        #expect(lab.attempts.map(\.route) == [.patternPlayer, .eventPlayer, .eventPlayer],
                "the right handle starts on the route the left one found")
        session.end()
    }

    /// CoreHaptics itself reads the pattern-data route's AHAP as one continuous event with the
    /// requested intensity and sharpness. Whether a controller's daemon accepts it is a hardware question.
    @Test func thePatternDataRouteIsAValidSingleContinuousEvent() throws {
        let data = try CHHapticEngine.ahap(0.5, 0.25)
        let dictionary = try #require(try JSONSerialization.jsonObject(with: data) as? [CHHapticPattern.Key: Any])
        let pattern = try CHHapticPattern(dictionary: dictionary)
        #expect(pattern.duration == 30)
        let event = try #require((dictionary[.pattern] as? [[String: Any]])?.first?["Event"] as? [String: Any])
        #expect(event["EventType"] as? String == "HapticContinuous")
        let values = (event["EventParameters"] as? [[String: Any]])?.compactMap { $0["ParameterValue"] as? Double }
        #expect(values == [0.5, 0.25])
    }

    @Test func productionEnginesStillComeFromTheControllersHaptics() {
        let haptics = FakeHaptics([.default, .all])
        let manager = ControllerManager(controllerProvider: { [XboxView(share: false, haptics: haptics)] })
        let session = manager.begin(sink: RecordingSink())
        _ = session.feedback(slot: 0, .rumble(low: 0x8000, high: 0))
        #expect(haptics.requested == [.default])
        session.end()
    }
}

@MainActor final class Recorder { var events: [ControllerManager.Event] = [] }

/// Scripted actuator engines. A rejected route throws the way the log shows and leaves its
/// engine unable to start again, like a CoreHaptics engine whose server connection broke.
@MainActor final class OutputLab {
    struct Play: Equatable { let locality: GCHapticsLocality; let route: HapticRoute }
    let rejecting: Set<HapticRoute>
    var outputs: [FakeOutput] = []
    var attempts: [Play] = []
    var plays: [Play] = []
    var made: Int { outputs.count }
    init(rejecting: Set<HapticRoute>) { self.rejecting = rejecting }
    func make(_ locality: GCHapticsLocality) -> FakeOutput {
        let output = FakeOutput(locality: locality, lab: self); outputs.append(output); return output
    }
}

@MainActor final class FakeOutput: HapticOutput {
    final class Effect: HapticEffect { var stopped = false; func stop() { stopped = true } }
    let locality: GCHapticsLocality
    unowned let lab: OutputLab
    var dead = false
    var stopped = false
    var effects: [Effect] = []
    /// Runs once inside the next successful play, before it returns (reentrancy probes).
    var onPlay: (() -> Void)?
    init(locality: GCHapticsLocality, lab: OutputLab) { self.locality = locality; self.lab = lab }
    private var failure: NSError { NSError(domain: "CHHapticErrorDomain", code: HapticRouteFallbackTests.serverInitFailed) }
    func start() throws { if dead { throw failure } }
    func stop() { stopped = true }
    func play(_ route: HapticRoute, intensity: Float, sharpness: Float) throws -> any HapticEffect {
        lab.attempts.append(.init(locality: locality, route: route))
        if lab.rejecting.contains(route) { dead = true; throw failure }
        lab.plays.append(.init(locality: locality, route: route))
        let effect = Effect(); effects.append(effect)
        if let hook = onPlay { onPlay = nil; hook() }
        return effect
    }
}
