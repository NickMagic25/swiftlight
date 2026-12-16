import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Session ownership (repair 4): each session's client ledger owns what that client may hold.
/// A call's result is recorded there even if the call ended the session, and the final
/// releases are built from it once every running call has returned. Native reports keep the
/// epoch they were published in, a source returned to an ended session is that session's
/// cleanup, and local work left by the settling bound continues on a later turn.
///
/// Transferred reproductions: R1 K1 (P17/P18), R2 R3-1..R3-3, QA E1–E4, and (repair 5) R1 L1
/// (P19), R2's departed-motion variants and QA O1. Each keeps its reviewer's host-facing oracle.
@Suite(.serialized) @MainActor struct SessionOwnershipTests {
    private func press(_ button: GCControllerButtonInput, _ value: Float, _ pad: GCExtendedGamepad) {
        let callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; button.setValue(value); pad.valueChangedHandler = callback
        callback?(pad, button)
    }

    /// Makes the GameController slot motion-capable with a live gyro rate (a GCMotion cannot be
    /// constructed in tests; samples go through `deliverGenericMotion`).
    private func enableMotion(_ manager: ControllerManager, slot: Int = 0) throws {
        let (base, _) = try #require(manager.genericDevices[slot])
        let device = ControllerDevice(route: base.route, kind: base.kind, features: base.features.union(.motion), buttons: base.buttons)
        manager.genericDevices[slot] = (device, .complete(device))
        var gate = MotionRateGate(); gate.setRate(.gyroscope, hz: 250)
        manager.motionGates[slot] = gate
    }

    private func gyro(_ x: Float) -> MotionSample { .init(sensor: .gyroscope, x: x, y: 0, z: 0) }

    // MARK: R1 K1 (P17/P18), R2 R3-2: a departure noted inside a call that then ends the session

    /// Controller A (slot 0, holding A) has left the provider; inside B's accepted state call
    /// the client pauses (whose refresh notes A's departure) and ends the session. A's
    /// removal, its `.removed` and then B's final release reach the old client, in order.
    @Test(arguments: [false, true])
    func aDepartureNotedInsideTheEndingCallIsReleasedWithItsRemovedEvent(viaNotification: Bool) throws {
        let a = GCController.withExtendedGamepad(), b = GCController.withExtendedGamepad()
        var connected = [a, b]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        var log: [String] = []
        manager.onEvent = { event in
            if case .removed(let slot, _) = event { log.append("removed \(slot)") }
        }
        sink.onEachState = { log.append("state \($0.slot) \($0.slots) \($0.state.buttons.rawValue)") }
        let session = manager.begin(sink: sink)
        let padA = try #require(a.extendedGamepad), padB = try #require(b.extendedGamepad)
        press(padA.buttonA, 1, padA)
        #expect(sink.frames.last == .init(slot: 0, slots: 3, state: .init(buttons: [.a])))
        sink.onState = {
            connected = [b]
            if viaNotification {
                NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: a)
            } else {
                session.pause()
            }
            session.end()
        }
        log = []
        press(padB.buttonB, 1, padB)
        #expect(!session.isActive)
        #expect(log == ["state 1 3 8192", "state 0 2 0", "removed 0", "state 1 0 0"], "\(log)")
        #expect(session.isQuiescent && !session.owesNeutralization)
    }

    /// The same departure followed by a replacing `begin` inside the call: the old client gets
    /// its removal and final release; none of them reaches the new client.
    @Test func aReplacingSessionNeverReceivesTheOldSessionsDeparture() throws {
        let a = GCController.withExtendedGamepad(), b = GCController.withExtendedGamepad()
        var connected = [a, b]
        let old = RecordingSink(), next = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        var removed: [UInt8] = []
        manager.onEvent = { if case .removed(let slot, _) = $0 { removed.append(slot) } }
        let session = manager.begin(sink: old)
        let padA = try #require(a.extendedGamepad), padB = try #require(b.extendedGamepad)
        press(padA.buttonA, 1, padA)
        var replacement: ControllerSession?
        old.onState = {
            connected = [b]
            session.pause()
            replacement = manager.begin(sink: next)
        }
        press(padB.buttonB, 1, padB)
        #expect(old.frames.suffix(2) == [.init(slot: 0, slots: 2, state: .neutral), .init(slot: 1, slots: 0, state: .neutral)])
        #expect(removed == [0], "the old attachment's `.removed`, once")
        #expect(next.arrivals.map(\.slot) == [1], "the new client knows only B")
        #expect(next.offeredFrames.allSatisfy { $0.slot == 1 }, "no old cleanup reaches the new client: \(next.offeredFrames)")
        #expect(session.isQuiescent && replacement?.isActive == true)
        replacement?.end()
    }

    /// A's own accepted state call notes A's departure and ends the session: that acceptance
    /// was A's press, offered before the departure, so it never counts as A's removal. The old
    /// client still gets slot 0's removal and its `.removed`.
    @Test func aDepartureNotedInsideItsOwnSlotsStateCallIsStillRemoved() throws {
        let a = GCController.withExtendedGamepad()
        var connected = [a]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        var log: [String] = []
        manager.onEvent = { if case .removed(let slot, _) = $0 { log.append("removed \(slot)") } }
        sink.onEachState = { log.append("state \($0.slot) \($0.slots) \($0.state.buttons.rawValue)") }
        let session = manager.begin(sink: sink)
        let pad = try #require(a.extendedGamepad)
        sink.onState = {
            connected = []
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: a)
            session.end()
        }
        log = []
        press(pad.buttonA, 1, pad)
        #expect(log == ["state 0 1 4096", "state 0 0 0", "removed 0"], "\(log)")
        #expect(session.isQuiescent)
    }

    /// A removal the client refused stays in its ledger: the end offers it again.
    @Test func aRemovalTheClientRefusedIsOfferedAgainInTheFinalReleases() throws {
        let a = GCController.withExtendedGamepad(), b = GCController.withExtendedGamepad()
        var connected = [a, b]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let padA = try #require(a.extendedGamepad)
        press(padA.buttonA, 1, padA)
        sink.stateResult = .blocked
        connected = [b]
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: a)
        // The removal (and B's re-offered state) were refused: both are owed.
        #expect(manager.stateOwed == [0, 1] && sink.offeredFrames.contains(.init(slot: 0, slots: 2, state: .neutral)))
        sink.stateResult = .accepted
        sink.ended = true
        session.end()
        #expect(sink.callsAfterEnd == ["state 0 2 0", "state 1 0 0"], "\(sink.callsAfterEnd)")
        #expect(session.isQuiescent)
    }

    // MARK: QA E1, R2 R3-2: the first accepted gyro around an end

    @Test(arguments: [false, true])
    func theFirstAcceptedGenericGyroEndingItsSessionGetsItsFinalZero(priorMoving: Bool) throws {
        let controller = GCController.withExtendedGamepad()
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { [controller] })
        let session = manager.begin(sink: sink)
        try enableMotion(manager)
        if priorMoving {
            manager.deliverGenericMotion([gyro(1)], index: 0, nowMs: 1)
            sink.log = []
        }
        var quiescentInside: Bool?
        sink.onMotion = { _ in
            sink.onMotion = nil
            session.end()
            quiescentInside = session.isQuiescent
            return .accepted
        }
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        #expect(sink.log == ["motion 0 2 3.0", "zero-gyro 0"], "the old client's final zero: \(sink.log)")
        #expect(sink.frames.last == .init(slot: 0, slots: 0, state: .neutral))
        #expect(quiescentInside == false && session.isQuiescent && !session.isActive)
    }

    /// Native control: the slot already kept its own accepted gyro; quiescence also waits for
    /// the source.
    @Test func theFirstAcceptedNativeGyroEndingItsSessionGetsItsFinalZero() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [] })
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        session.transportReady()
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        session.feedback(slot: 0, .motionRate(.gyroscope, hz: 250))
        sink.onMotion = { _ in sink.onMotion = nil; session.end(); return .accepted }
        source.send(.motion(1, [gyro(3)]))
        await drainMain()
        #expect(sink.log == ["motion 0 2 3.0", "zero-gyro 0"])
        #expect(sink.frames.last == .init(slot: 0, slots: 0, state: .neutral))
        #expect(!session.isQuiescent)
        source.finishStop()
        await drainMain()
        #expect(session.isQuiescent)
    }

    // MARK: QA E2, R2 R3-2: an arrival accepted by the call that ended the session

    @Test(arguments: [false, true])
    func anArrivalAcceptedByTheEndingCallGetsItsFinalRemoval(native: Bool) async {
        let controller = GCController.withExtendedGamepad()
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { native ? [] : [controller] }, neutralizationRetryDelays: [5])
        if !native { sink.arrivalResult = .blocked }
        var attached = 0
        manager.onEvent = { if case .attached = $0 { attached += 1 } }
        let session = manager.begin(sink: sink, nativeSource: { publish in source.publish = publish; return source })
        if native { session.transportReady() }
        sink.arrivalResult = .accepted
        var quiescentInside: Bool?
        sink.onArrival = { session.end(); quiescentInside = session.isQuiescent; sink.ended = true }
        if native {
            source.send(.connected(1, .init(transport: .usb)))
            source.send(.input(1, steamButtonReport(pressed: false)))
            await drainMain()
            #expect(!session.isQuiescent, "the source still owns its cleanup")
            source.finishStop()
            await drainMain()
        } else {
            session.retryOwedNeutralization()
        }
        #expect(sink.arrivals.map(\.slot) == [0] && quiescentInside == false)
        #expect(sink.callsAfterEnd == ["state 0 0 0"], "only the removal of the accepted arrival: \(sink.callsAfterEnd)")
        #expect(attached == 0, "nothing is published for an ended session")
        #expect(session.isQuiescent && !session.isActive)
    }

    // MARK: QA E4, R2 R3-3: a source returned to a session its factory ended

    @Test func aSourceReturnedByAFactoryThatEndedTheSessionOwnsItsQuiescence() async {
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [] })
        var active: ControllerSession?
        let session = manager.begin(sink: sink, nativeSource: { _ in active?.end(); return source })
        active = session
        session.transportReady()
        #expect(source.stops == 1 && source.starts == 0, "never started, stopped once")
        #expect(!session.isQuiescent, "the returned source still owns its stop")
        await drainMain()
        #expect(!session.isQuiescent)
        source.finishStop()
        await drainMain()
        #expect(session.isQuiescent)
    }

    /// Controls: a factory that ends its session and returns nothing, one that returns
    /// nothing, and an ordinary source ended later, each quiesce exactly when their cleanup
    /// has finished.
    @Test func sourceFactoryQuiescenceControls() async {
        let manager = ControllerManager(controllerProvider: { [] })
        var active: ControllerSession?
        let ended = manager.begin(sink: RecordingSink(), nativeSource: { _ in active?.end(); return nil })
        active = ended
        ended.transportReady()
        #expect(ended.isQuiescent, "no source: only the final releases")

        let none = manager.begin(sink: RecordingSink(), nativeSource: { _ in nil })
        none.transportReady()
        #expect(!none.isQuiescent)
        none.end()
        #expect(none.isQuiescent)

        let source = FakeNativeSource()
        let normal = manager.begin(sink: RecordingSink(), nativeSource: { publish in source.publish = publish; return source })
        normal.transportReady()
        #expect(source.starts == 1)
        normal.end()
        #expect(!normal.isQuiescent && source.stops == 1)
        source.finishStop()
        await drainMain()
        #expect(normal.isQuiescent)
    }

    // MARK: R2 R3-1: the report's published epoch survives the takeover refresh

    /// The generic Steam view's removal call (takeover's refresh, before the native arrival is
    /// offered) pauses, publishes held A in the paused epoch and resumes. The native slot
    /// waits for the resume baseline: held A stays filtered and fresh B is 8192, not 12288.
    /// The callback is chosen by what it is, the state removing slot 0 (slot 0 left out of its
    /// mask), not by being the next state: GameController notifications are process-wide, and
    /// another controller's connect refreshes this manager too, offering ordinary states first.
    /// `unrelatedNotification` delivers one such connect between the queued takeover and its
    /// handling, so a passing run shows the removal callback ran with that interference.
    @Test(arguments: [false, true])
    func aPauseAndResumeInTheTakeoverRefreshKeepsHeldInputFiltered(unrelatedNotification: Bool) async throws {
        let generic = TakeoverSteamView()
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [generic] }, neutralizationRetryDelays: [5])
        var nativeHandles: [ControllerAttachment] = [], removedHandles: [ControllerAttachment] = []
        manager.onEvent = { event in
            if case .attached(_, let device, let handle) = event, device.route == .nativeSteam(.usb) { nativeHandles.append(handle) }
            if case .removed(_, let handle) = event { removedHandles.append(handle) }
        }
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        defer { session.end() }
        #expect(GameControllerDevices.isSteamController(generic))
        // The Steam view plays through GameController only once the native route has said it
        // cannot claim it (here: access denied, later restored by the link connecting below).
        session.transportReady()
        #expect(session.attachment(slot: 0) == nil, "held for the native claim")
        source.send(.accessDenied(inputMonitoringGranted: true))
        await drainMain()
        let genericHandle = try #require(session.attachment(slot: 0))
        var removalCallbacks = 0, statesBeforeRemoval = 0
        sink.onEachState = { frame in
            guard frame.slot == 0, frame.slots & 1 == 0 else {
                if removalCallbacks == 0 { statesBeforeRemoval += 1 }
                return
            }
            removalCallbacks += 1
            guard removalCallbacks == 1 else { return }
            #expect(session.attachment(slot: 0) == nil && nativeHandles.isEmpty, "inside takeover's refresh")
            session.pause()
            source.send(.input(1, steamButtonReport(pressed: true)))
            session.resume()
        }
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        if unrelatedNotification {
            NotificationCenter.default.post(name: .GCControllerDidConnect, object: GCController.withExtendedGamepad())
            #expect(statesBeforeRemoval > 0 && removalCallbacks == 0,
                    "the unrelated refresh offered an ordinary state before the takeover was handled")
        }
        await drainMain()
        #expect(removalCallbacks == 1 && source.resumes == [2])
        #expect(nativeHandles.count == 1 && session.attachment(slot: 0) == nativeHandles.first)
        #expect(removedHandles == [genericHandle])
        #expect(sink.frames.allSatisfy { $0.state.buttons.isEmpty }, "the paused-epoch A is rejected")
        var bytes = [UInt8](repeating: 0, count: 46)
        bytes[0] = 0x45; bytes[2] = 3
        let heldAPlusFreshB = try #require(bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
        #expect(heldAPlusFreshB.state.buttons == [.a, .b])
        source.send(.input(1, heldAPlusFreshB))
        await drainMain()
        #expect(sink.frames.last?.state.buttons == [.b], "held A stays filtered: \(sink.frames.map { $0.state.buttons.rawValue })")
    }

    /// MR22 hardware report: a Steam Controller reached the host as an Xbox controller under Auto
    /// Detect (and with the Steam profile on MR24), and the host kept that identity across
    /// reconnects until its application quit. Before the fix the client announced the Steam
    /// Controller's GameController view first (`arrival(0, gameController)`, removed, then
    /// `arrival(0, nativeSteam)`), so the host created and enumerated a virtual controller
    /// without the native route's Steam capabilities (Vibepollo vhf_gamepad_policy.cpp:66-98 at
    /// 227cd5e gives such an arrival its automatic profile). Replayed through the host's slot
    /// rules (src/input.cpp: an arrival for an allocated slot is ignored; a state whose mask
    /// omits a slot frees it), the only virtual controller the host ever creates must be the
    /// native one.
    @Test func aNativeSteamControllerIsTheOnlyArrivalTheHostSees() async throws {
        let generic = TakeoverSteamView()
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [generic] }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        defer { session.end() }
        session.transportReady()
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        var host: [UInt8: ControllerDevice.Route] = [:], created: [ControllerDevice.Route] = []
        for call in sink.wire {
            switch call {
            case .arrival(let slot, let route):
                if host[slot] == nil { host[slot] = route; created.append(route) }
            case .state(let slots): host = host.filter { slots & (1 << $0.key) != 0 }
            }
        }
        let native = try #require(sink.arrivals.last { $0.device.route == .nativeSteam(.usb) })
        #expect(host[native.slot] == .nativeSteam(.usb), "host keeps \(host) after \(sink.wire)")
        #expect(created == [.nativeSteam(.usb)], "virtual controllers created: \(created) from \(sink.wire)")
    }

    /// Without a native claim, the Steam Controller's GameController view plays: at once when
    /// the source reports it cannot open the controller, otherwise when the claim window ends.
    @Test(arguments: [true, false])
    func anUnclaimedSteamViewIsAnnouncedWhenTheNativeRouteCannotClaimIt(accessDenied: Bool) async throws {
        let generic = TakeoverSteamView()
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [generic] }, neutralizationRetryDelays: [5],
                                        nativeClaimWindow: accessDenied ? 60 : 0.05)
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        defer { session.end() }
        session.transportReady()
        await drainMain()
        #expect(sink.arrivals.isEmpty, "held while the native source may claim it")
        if accessDenied {
            source.send(.accessDenied(inputMonitoringGranted: false))
            await drainMain()
        } else {
            let deadline = ContinuousClock.now + .seconds(3)
            while sink.arrivals.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(sink.arrivals.map(\.device.route) == [.gameController] && session.attachment(slot: 0) != nil)
    }

    /// A Steam Controller that wakes during the stream (a Puck's controller turning on) shows
    /// its GameController view and its native link at about the same time: the view waits for
    /// the native claim from its own connection, and plays if the window passes unclaimed.
    @Test(arguments: [true, false])
    func aSteamViewConnectingMidStreamWaitsForItsNativeClaim(claimed: Bool) async throws {
        let generic = TakeoverSteamView()
        var connected: [GCController] = []
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5],
                                        nativeClaimWindow: 0.2)
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        defer { session.end() }
        session.transportReady()
        let deadline = ContinuousClock.now + .seconds(3)
        // The stream-start window passes with nothing to claim.
        try await Task.sleep(for: .milliseconds(300))
        connected = [generic]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: generic)
        await drainMain()
        #expect(sink.arrivals.isEmpty, "the new view waits for the native claim")
        if claimed {
            source.send(.connected(1, .init(transport: .puck)))
            source.send(.input(1, steamButtonReport(pressed: false)))
            await drainMain()
            try await Task.sleep(for: .milliseconds(300))
            await drainMain()
            #expect(sink.arrivals.map(\.device.route) == [.nativeSteam(.puck)], "\(sink.wire)")
        } else {
            while sink.arrivals.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(sink.arrivals.map(\.device.route) == [.gameController])
        }
    }

    /// Only Steam Controller views wait; any other controller is announced as before.
    @Test func otherControllersAreNotHeldForTheNativeClaim() async throws {
        let pad = GCController.withExtendedGamepad()
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [pad] }, neutralizationRetryDelays: [5], nativeClaimWindow: 60)
        let session = manager.begin(sink: sink, nativeSource: { publish in source.publish = publish; return source })
        defer { session.end() }
        session.transportReady()
        await drainMain()
        #expect(sink.arrivals.map(\.device.route) == [.gameController])
    }

    /// Control: the same takeover with no callback admits the first report as current.
    @Test func anUndisturbedTakeoverAdmitsItsCurrentReport() async throws {
        let generic = TakeoverSteamView()
        let sink = RecordingSink(), source = FakeNativeSource()
        let manager = ControllerManager(controllerProvider: { [generic] }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        defer { session.end() }
        session.transportReady()
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        await drainMain()
        source.send(.input(1, steamButtonReport(pressed: true)))
        await drainMain()
        #expect(source.resumes.isEmpty && sink.frames.last?.state.buttons == [.a], "a fresh press after a current first report")
    }

    // MARK: QA E3: finite local work beyond the settling bound

    /// A local handler that replaces itself from its own `.attached` six times (0…6) is seeded
    /// to the end on later turns, and the current handler receives fresh input. Nothing fails.
    @Test func aFiniteHandlerReplacementChainFinishesAndTheLatestHandlerReceivesInput() async throws {
        let controller = GCController.withExtendedGamepad()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [0.01, 0.01])
        let sink = RecordingSink()
        let session = manager.begin(sink: sink)
        session.pause()
        var attached: [Int] = [], changed: [Int] = []
        func handler(_ number: Int) -> @MainActor (Int, ControllerManager.LocalInput) -> Void {
            { _, event in
                switch event {
                case .attached:
                    attached.append(number)
                    if number < 6 {
                        manager.setLocalInputHandler(nil)
                        manager.setLocalInputHandler(handler(number + 1))
                    }
                case .changed: changed.append(number)
                case .removed: break
                }
            }
        }
        manager.setLocalInputHandler(handler(0))
        #expect(attached.count <= 5, "each turn is bounded: \(attached)")
        await drainMain()
        #expect(attached == [0, 1, 2, 3, 4, 5, 6], "\(attached)")
        let pad = try #require(controller.extendedGamepad)
        press(pad.buttonB, 1, pad)
        #expect(changed == [6] && manager.deliversLocalInput)
        try await Task.sleep(for: .milliseconds(80))
        #expect(sink.cleanupFailures == 0 && !session.owesNeutralization)
        manager.setLocalInputHandler(nil)
        session.end()
    }

    /// A chain cancelled (cleared) or superseded (replaced from outside) before its
    /// continuation runs is never revived: only the newest registration is ever seeded.
    @Test(arguments: [false, true])
    func aCancelledOrSupersededChainIsNotRevived(supersede: Bool) async {
        let controller = GCController.withExtendedGamepad()
        let manager = ControllerManager(controllerProvider: { [controller] }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: RecordingSink())
        session.pause()
        var attached: [Int] = []
        func handler(_ number: Int) -> @MainActor (Int, ControllerManager.LocalInput) -> Void {
            { _, event in
                guard case .attached = event else { return }
                attached.append(number)
                if number < 100 {
                    manager.setLocalInputHandler(nil)
                    manager.setLocalInputHandler(handler(number + 1))
                }
            }
        }
        manager.setLocalInputHandler(handler(0))
        let bounded = attached
        #expect(bounded == [0, 1, 2, 3, 4])
        if supersede {
            manager.setLocalInputHandler(handler(1000))
            #expect(attached == bounded + [1000], "the newer registration seeds itself")
        } else {
            manager.setLocalInputHandler(nil)
        }
        await drainMain()
        #expect(attached == bounded + (supersede ? [1000] : []), "no superseded or cleared handler runs: \(attached)")
        manager.setLocalInputHandler(nil)
        session.end()
    }

    // MARK: Ownership release

    /// After quiescence nothing keeps the ended session's client: its ledger and final
    /// releases are gone. While a call that ended it is running, the client is still owned.
    @Test func anEndedSessionReleasesItsClientOnceQuiescent() throws {
        let controller = GCController.withExtendedGamepad()
        let manager = ControllerManager(controllerProvider: { [controller] })
        weak var weakClient: RecordingSink?
        var session: ControllerSession?
        var retainedInside: Bool?
        do {
            let client = RecordingSink()
            weakClient = client
            session = manager.begin(sink: client)
            client.onState = { [weak client] in
                session?.end()
                retainedInside = client != nil
            }
        }
        let pad = try #require(controller.extendedGamepad)
        press(pad.buttonA, 1, pad)
        #expect(retainedInside == true)
        #expect(session?.isQuiescent == true && !(session?.isActive ?? true))
        #expect(weakClient == nil, "the manager keeps nothing of the ended client")
    }

    // MARK: R1 L1 (P19), R2 departed motion, QA O1: an accepted gyro across its attachment's departure

    enum DepartingCall: CaseIterable { case pause, pauseEnd }

    /// The provider has dropped the controller; inside its first moving gyro call (no earlier
    /// motion) the client pauses, or pauses and ends, so the refresh turns the exposure into a
    /// departure while the sample is still in flight. Whether the client records the sample
    /// before or after reacting, the accepted rate is that exact attachment's fact: its old
    /// client gets the zero, then the removal state and `.removed`.
    @Test(arguments: DepartingCall.allCases, [false, true])
    func aFirstMovingGyroWhoseCallDepartsItsAttachmentStillGetsItsZero(inside: DepartingCall, logsFirst: Bool) async throws {
        let controller = GCController.withExtendedGamepad()
        var present = [controller]
        let sink = RecordingSink()
        sink.motionLogsBeforeHook = logsFirst
        let manager = ControllerManager(controllerProvider: { present }, neutralizationRetryDelays: [0.01, 0.01])
        var removed: [UInt8] = []
        manager.onEvent = { if case .removed(let slot, _) = $0 { removed.append(slot) } }
        let session = manager.begin(sink: sink)
        try enableMotion(manager)
        sink.onMotion = { _ in
            sink.onMotion = nil
            present = []
            session.pause()
            if inside == .pauseEnd { session.end() }
            return nil
        }
        manager.deliverGenericMotion([gyro(4)], index: 0, nowMs: 20)
        await drainMain()
        #expect(sink.log == ["motion 0 2 4.0", "zero-gyro 0"], "\(inside) logsFirst=\(logsFirst): \(sink.log)")
        #expect(sink.frames.last == .init(slot: 0, slots: 0, state: .neutral), "slot 0 removal: \(sink.frames)")
        #expect(removed == [0])
        #expect(!session.owesNeutralization && sink.cleanupFailures == 0)
        session.end()
    }

    /// R2's executed variants: the controller disconnects inside its first moving gyro call
    /// (0), then the session ends (1), is replaced while a new pad connects (2), or a new pad
    /// takes slot 0 in the same session (3). The old client gets its zero; the new attachment
    /// is distinct and its client receives none of the old cleanup; old feedback stays refused.
    @Test(arguments: [0, 1, 2, 3])
    func aFirstMovingGyroWhoseCallDisconnectsItsAttachmentStillGetsItsZero(mode: Int) async throws {
        let original = GCController.withExtendedGamepad()
        let replacementPad = GCController.withExtendedGamepad()
        var connected = [original]
        let old = RecordingSink(), next = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: old)
        let oldAttachment = try #require(session.attachment(slot: 0))
        try enableMotion(manager)
        var replacement: ControllerSession?
        old.onMotion = { _ in
            old.onMotion = nil
            connected = mode == 3 ? [replacementPad] : []
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: original)
            if mode == 1 { session.end() }
            if mode == 2 { connected = [replacementPad]; replacement = manager.begin(sink: next) }
            return .accepted
        }
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        await drainMain()
        #expect(old.log.suffix(2) == ["motion 0 2 3.0", "zero-gyro 0"], "mode \(mode): old client \(old.log)")
        #expect(old.log.filter { $0 == "zero-gyro 0" }.count == 1)
        #expect(old.frames.contains(.init(slot: 0, slots: 0, state: .neutral)), "old removal: \(old.frames)")
        #expect(next.log.isEmpty && !next.frames.contains { $0.slots == 0 }, "no old cleanup at the new client: \(next.log)")
        if mode == 3 {
            let current = try #require(session.attachment(slot: 0))
            #expect(current != oldAttachment)
            #expect(session.feedback(to: oldAttachment, .rumble(low: 1, high: 1)) == .detached)
            #expect(manager.hostGyroMoving.isEmpty, "the new pad holds no old motion")
        }
        if mode == 2 {
            let current = try #require(replacement?.attachment(slot: 0))
            #expect(current != oldAttachment)
            #expect(session.feedback(to: oldAttachment, .rumble(low: 1, high: 1)) == .ended)
            #expect(manager.hostGyroMoving.isEmpty, "the new client holds no old motion")
        }
        #expect(old.cleanupFailures == 0 && next.cleanupFailures == 0)
        session.end()
        replacement?.end()
    }

    /// The mirror: a zero accepted from a call that disconnects its moving attachment already
    /// stopped the host. It is the only zero; nothing stays owed and nothing fails.
    @Test func anAcceptedZeroWhoseCallDepartsItsAttachmentSettlesIt() async throws {
        let original = GCController.withExtendedGamepad()
        var connected = [original]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [0.01, 0.01])
        let session = manager.begin(sink: sink)
        try enableMotion(manager)
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        sink.onMotion = { _ in
            sink.onMotion = nil
            connected = []
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: original)
            return .accepted
        }
        manager.deliverGenericMotion([.zero(.gyroscope)], index: 0, nowMs: 20)
        await drainMain()
        #expect(sink.log == ["motion 0 2 3.0", "zero-gyro 0"], "one zero: \(sink.log)")
        #expect(sink.frames.last == .init(slot: 0, slots: 0, state: .neutral))
        #expect(!session.owesNeutralization && sink.cleanupFailures == 0)
        session.end()
        #expect(sink.log.filter { $0 == "zero-gyro 0" }.count == 1, "no obsolete zero in the final releases")
    }

    /// Control (R2): motion accepted before the departing call already owed its zero.
    @Test func aPriorMovingGyroDepartingInsideItsCallGetsItsZero() async throws {
        let original = GCController.withExtendedGamepad()
        var connected = [original]
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        try enableMotion(manager)
        manager.deliverGenericMotion([gyro(1)], index: 0, nowMs: 1)
        sink.onMotion = { _ in
            sink.onMotion = nil
            connected = []
            NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: original)
            return .accepted
        }
        manager.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        await drainMain()
        #expect(sink.log == ["motion 0 2 1.0", "motion 0 2 3.0", "zero-gyro 0"])
        session.end()
    }
}

/// A GameController view of a Steam Controller, which native takeover releases.
private final class TakeoverSteamView: GCController {
    private let backing = GCController.withExtendedGamepad()
    override var vendorName: String? { "Steam Controller" }
    override var extendedGamepad: GCExtendedGamepad? { backing.extendedGamepad }
}
