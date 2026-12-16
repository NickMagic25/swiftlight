import Foundation
import Testing
@testable import MoonlightControllerCore

struct SteamControllerBluetoothFlowTests {
    typealias Flow = SteamControllerBluetoothFlow
    let a = UUID(), b = UUID()

    @Test func noManagerIsCreatedBeforeConnectAndStreamStartNeverPrompts() {
        var flow = Flow(authorization: .notDetermined, remembered: a, userDisconnected: false)
        #expect(flow.display == .permissionNotAsked)
        #expect(flow.handle(.streamStarting).isEmpty)
        #expect(flow.handle(.becameActive).isEmpty)
        #expect(flow.handle(.connectTapped) == [.createManager])
        #expect(flow.display == .looking)
        #expect(flow.handle(.managerState(.unknown, .notDetermined)).isEmpty, "waits for power on")
        #expect(flow.handle(.managerState(.on, .allowed)) == [.retrieve(quiet: false)])
    }

    @Test func denialAndRadioStatesMapToTheirPages() {
        var flow = Flow(authorization: .notDetermined, remembered: nil, userDisconnected: false)
        _ = flow.handle(.connectTapped)
        #expect(flow.handle(.managerState(.unknown, .denied)).isEmpty)
        #expect(flow.display == .denied)
        #expect(flow.handle(.connectTapped).isEmpty)
        var off = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = off.handle(.connectTapped); _ = off.handle(.managerState(.off, .allowed))
        #expect(off.display == .bluetoothOff)
        #expect(Flow(authorization: .restricted, remembered: nil, userDisconnected: false).display == .restricted)
        var unsupported = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = unsupported.handle(.connectTapped); _ = unsupported.handle(.managerState(.unsupported, .allowed))
        #expect(unsupported.display == .unsupported)
    }

    private func ready(_ flow: inout Flow, _ id: UUID) {
        _ = flow.handle(.connectTapped); _ = flow.handle(.managerState(.on, .allowed))
        _ = flow.handle(.retrieved([id])); _ = flow.handle(.firstInput(id))
    }

    @Test func oneConnectedControllerConnectsAndFirstInputMeansPairingAccepted() {
        var flow = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = flow.handle(.connectTapped); _ = flow.handle(.managerState(.on, .allowed))
        #expect(flow.handle(.retrieved([a, a])) == [.connect(a), .schedulePairingTimeout(a)])
        #expect(flow.display == .connecting)
        #expect(flow.handle(.firstInput(b)).isEmpty, "another peripheral's input is ignored")
        #expect(flow.handle(.firstInput(a)) == [.remember(a)])
        #expect(flow.display == .connected(vibrationStopped: false))
        #expect(flow.handle(.pairingTimeout(a)).isEmpty, "a stale timeout after readiness is ignored")
        _ = flow.handle(.outputRetired)
        #expect(flow.display == .connected(vibrationStopped: true))
    }

    @Test func scanChoosesAutomaticallyForOneAndListsSeveral() {
        var one = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = one.handle(.connectTapped); _ = one.handle(.managerState(.on, .allowed))
        #expect(one.handle(.retrieved([])) == [.scan])
        #expect(one.handle(.discovered(a)) == [.scheduleChoice])
        #expect(one.handle(.discovered(a)).isEmpty)
        #expect(one.handle(.choiceDue) == [.stopScan, .connect(a), .schedulePairingTimeout(a)])

        var two = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = two.handle(.connectTapped); _ = two.handle(.managerState(.on, .allowed)); _ = two.handle(.retrieved([]))
        _ = two.handle(.discovered(a)); _ = two.handle(.discovered(b))
        #expect(two.handle(.choiceDue) == [.stopScan])
        #expect(two.display == .choosing(count: 2))
        #expect(two.handle(.chose(UUID())).isEmpty)
        #expect(two.handle(.chose(b)) == [.connect(b), .schedulePairingTimeout(b)])

        var none = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = none.handle(.connectTapped); _ = none.handle(.managerState(.on, .allowed)); _ = none.handle(.retrieved([]))
        #expect(none.handle(.scanEnded).isEmpty)
        #expect(none.display == .notFound)
    }

    @Test func pairingTimeoutAndFailedConnectShowCouldNotConnect() {
        var flow = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = flow.handle(.connectTapped); _ = flow.handle(.managerState(.on, .allowed)); _ = flow.handle(.retrieved([a]))
        #expect(flow.handle(.pairingTimeout(a)) == [.cancelConnection(a)])
        #expect(flow.display == .couldNotConnect)
        #expect(flow.handle(.connectTapped) == [.retrieve(quiet: false)])
        _ = flow.handle(.retrieved([a]))
        _ = flow.handle(.connectFailed(a))
        #expect(flow.display == .couldNotConnect)
    }

    @Test func linkLossReconnectsSilentlyWithinABoundedWindow() {
        var flow = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        ready(&flow, a)
        #expect(flow.handle(.disconnected(a)) == [.connect(a), .scheduleReconnectWindow(a)])
        #expect(flow.display == .reconnecting)
        #expect(flow.handle(.firstInput(a)).isEmpty, "already remembered")
        #expect(flow.display == .connected(vibrationStopped: false))
        _ = flow.handle(.disconnected(a))
        #expect(flow.handle(.reconnectWindowEnded(a)) == [.cancelConnection(a)])
        #expect(flow.display == .notFound)
    }

    @Test func explicitDisconnectStopsAutomaticAttemptsUntilTheNextConnect() {
        var flow = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        ready(&flow, a)
        #expect(flow.handle(.disconnectTapped) == [.cancelConnection(a), .setUserDisconnected(true)])
        #expect(flow.display == .disconnectedByUser)
        #expect(flow.handle(.disconnected(a)).isEmpty, "no reconnect after the user's disconnect")
        #expect(flow.handle(.streamStarting).isEmpty)
        #expect(flow.handle(.becameActive).isEmpty)
        #expect(flow.handle(.connectTapped) == [.setUserDisconnected(false), .retrieve(quiet: false)])
        // Persisted intent survives relaunch.
        var relaunched = Flow(authorization: .allowed, remembered: a, userDisconnected: true)
        #expect(relaunched.handle(.becameActive).isEmpty)
    }

    @Test func cancelReturnsToThePriorStateAndCancelWhileReconnectingIsADisconnect() {
        var flow = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = flow.handle(.connectTapped); _ = flow.handle(.managerState(.on, .allowed)); _ = flow.handle(.retrieved([]))
        #expect(flow.handle(.cancelTapped) == [.stopScan])
        #expect(flow.display == .notConnected)
        ready(&flow, a)
        _ = flow.handle(.disconnected(a))
        #expect(flow.handle(.cancelTapped) == [.cancelConnection(a), .setUserDisconnected(true)])
        #expect(flow.display == .disconnectedByUser)
    }

    @Test func rememberedControllerReconnectsQuietlyOnForegroundAndReleasesOnBackground() {
        var flow = Flow(authorization: .allowed, remembered: a, userDisconnected: false)
        #expect(flow.handle(.becameActive) == [.createManager])
        #expect(flow.display == .notConnected, "no visible attempt before power")
        #expect(flow.handle(.managerState(.on, .allowed)) == [.retrieve(quiet: true)])
        #expect(flow.handle(.retrieved([b, a])) == [.connect(a), .schedulePairingTimeout(a)], "prefers the remembered one")
        #expect(flow.handle(.firstInput(a)).isEmpty)
        #expect(flow.handle(.enteredBackground) == [.cancelConnection(a)])
        #expect(flow.handle(.disconnected(a)).isEmpty, "a released link is not a loss")
        #expect(flow.handle(.streamStarting) == [.retrieve(quiet: true)])
        _ = flow.handle(.retrieved([]))
        #expect(flow.handle(.discovered(b)).isEmpty, "a quiet attempt connects only the remembered controller")
        #expect(flow.handle(.scanEnded).isEmpty)
        #expect(flow.display == .notConnected, "a background attempt never shows a failure")
    }

    // QA F5, R2-2: transient inactivity (iOS's pairing alert) sends nothing; real background
    // releases every explicit or quiet attempt, including one waiting for the manager.
    @Test func backgroundReleasesEveryAttemptAndALateFirstInputIsNotAdmitted() {
        var scanning = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = scanning.handle(.connectTapped); _ = scanning.handle(.managerState(.on, .allowed))
        #expect(scanning.handle(.retrieved([])) == [.scan])
        #expect(scanning.handle(.enteredBackground) == [.stopScan])
        #expect(scanning.display == .notConnected)

        var choosing = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = choosing.handle(.connectTapped); _ = choosing.handle(.managerState(.on, .allowed))
        _ = choosing.handle(.retrieved([a, b]))
        #expect(choosing.handle(.enteredBackground).isEmpty || choosing.phase == .idle)
        #expect(choosing.phase == .idle)

        var connecting = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = connecting.handle(.connectTapped); _ = connecting.handle(.managerState(.on, .allowed))
        _ = connecting.handle(.retrieved([a]))
        #expect(connecting.display == .connecting)
        #expect(connecting.handle(.enteredBackground) == [.cancelConnection(a)])
        #expect(connecting.handle(.firstInput(a)).isEmpty)
        #expect(connecting.phase == .idle && connecting.remembered == nil, "a released attempt never becomes ready or remembered")

        var waiting = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        #expect(waiting.handle(.connectTapped) == [.createManager])
        #expect(waiting.handle(.enteredBackground).isEmpty)
        #expect(waiting.handle(.managerState(.on, .allowed)).isEmpty, "the pending attempt ended with the background")
        #expect(waiting.phase == .idle)
    }

    // QA RQ2 / R2 F1: late manager and radio callbacks after backgrounding never restart work,
    // for a remembered, a user-disconnected or no remembered controller.
    @Test func lateManagerAndRadioCallbacksAfterBackgroundStartNothing() {
        for (remembered, disconnected) in [(Optional(a), false), (Optional(a), true), (nil, false)] {
            var late = Flow(authorization: .allowed, remembered: remembered, userDisconnected: disconnected)
            _ = late.handle(.becameActive)
            _ = late.handle(.enteredBackground)
            #expect(late.handle(.managerState(.on, .allowed)).isEmpty)
            #expect(late.handle(.retrieved([a])).isEmpty)
            #expect(late.phase == .idle)
        }
        var cycled = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        ready(&cycled, a)
        _ = cycled.handle(.enteredBackground)
        _ = cycled.handle(.managerState(.off, .allowed))
        #expect(cycled.handle(.managerState(.on, .allowed)).isEmpty, "radio back while backgrounded")
        _ = cycled.handle(.managerState(.unknown, .allowed))
        #expect(cycled.handle(.managerState(.on, .allowed)).isEmpty, "reset while backgrounded")
        #expect(cycled.handle(.becameActive) == [.retrieve(quiet: true)], "foreground restores the intent")
    }

    // QA F3: Cancel shown during a quiet foreground or stream-start reconnect stops retrying (S6 → S9).
    @Test func cancelDuringQuietReconnectDisconnectsByUser() {
        var flow = Flow(authorization: .allowed, remembered: a, userDisconnected: false)
        _ = flow.handle(.becameActive); _ = flow.handle(.managerState(.on, .allowed))
        _ = flow.handle(.retrieved([a]))
        #expect(flow.display == .reconnecting)
        #expect(flow.handle(.cancelTapped) == [.cancelConnection(a), .setUserDisconnected(true)])
        #expect(flow.display == .disconnectedByUser)
        #expect(flow.handle(.streamStarting).isEmpty)
    }

    // QA F4: reset or off drops the route; powered on again returns to the remembered intent,
    // except after an explicit Disconnect.
    @Test func radioResetAndPowerCycleFollowActualOwnershipAndIntent() {
        var reset = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        ready(&reset, a)
        #expect(reset.remembered == a)
        #expect(reset.handle(.managerState(.unknown, .allowed)).isEmpty)
        #expect(reset.display == .notConnected, "no Connected without a route")
        #expect(reset.handle(.managerState(.on, .allowed)) == [.retrieve(quiet: true)])
        #expect(reset.handle(.retrieved([a])) == [.connect(a), .schedulePairingTimeout(a)])

        var connecting = Flow(authorization: .allowed, remembered: a, userDisconnected: false)
        _ = connecting.handle(.connectTapped); _ = connecting.handle(.managerState(.on, .allowed))
        _ = connecting.handle(.retrieved([a]))
        _ = connecting.handle(.managerState(.unknown, .allowed))
        #expect(connecting.handle(.managerState(.on, .allowed)) == [.retrieve(quiet: true)])

        var cycled = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        ready(&cycled, a)
        _ = cycled.handle(.managerState(.off, .allowed))
        #expect(cycled.display == .bluetoothOff)
        #expect(cycled.handle(.managerState(.on, .allowed)) == [.retrieve(quiet: true)])

        var disconnected = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        ready(&disconnected, a)
        _ = disconnected.handle(.disconnectTapped)
        _ = disconnected.handle(.managerState(.off, .allowed))
        #expect(disconnected.handle(.managerState(.on, .allowed)).isEmpty, "Disconnect stays intentional")
        #expect(disconnected.display == .disconnectedByUser)
    }

    // R2-1: access granted in Settings while the app was alive is seen on return without relaunch;
    // a revoke while connected ends the route.
    @Test func authorizationIsRefreshedOnReturnAndRevokeEndsTheRoute() {
        var flow = Flow(authorization: .denied, remembered: nil, userDisconnected: false)
        #expect(flow.display == .denied)
        #expect(flow.handle(.authorization(.allowed)).isEmpty)
        #expect(flow.display == .notConnected)
        #expect(flow.handle(.connectTapped) == [.createManager])

        var remembered = Flow(authorization: .denied, remembered: a, userDisconnected: false)
        _ = remembered.handle(.authorization(.allowed))
        #expect(remembered.handle(.becameActive) == [.createManager], "quiet reconnect once allowed")

        var revoked = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        ready(&revoked, a)
        #expect(revoked.handle(.authorization(.denied)) == [.cancelConnection(a)])
        #expect(revoked.display == .denied)
        var restricted = Flow(authorization: .allowed, remembered: nil, userDisconnected: false)
        #expect(restricted.handle(.authorization(.restricted)).isEmpty)
        #expect(restricted.display == .restricted)
        #expect(restricted.handle(.connectTapped).isEmpty)
    }
}

/// The adapter's admission seam: which CoreBluetooth callbacks belong to the current attempt.
struct SteamControllerBluetoothOwnershipTests {
    let a = UUID(), b = UUID()

    // QA F1: cancel A, connect B, then late A discovery/input cannot take B's place.
    @Test func cancelledAttemptCallbacksAreNotAdmitted() {
        var flow = SteamControllerBluetoothFlow(authorization: .allowed, remembered: nil, userDisconnected: false)
        var own = SteamControllerBluetoothOwnership()
        _ = flow.handle(.connectTapped); _ = flow.handle(.managerState(.on, .allowed))
        _ = flow.handle(.retrieved([a, b])); _ = flow.handle(.choiceDue)
        #expect(flow.handle(.chose(a)) == [.connect(a), .schedulePairingTimeout(a)])
        #expect(own.didConnect(a, owner: flow.peripheral) == true)
        #expect(own.admits(a, owner: flow.peripheral))
        // Cancel A, connect B.
        for command in flow.handle(.cancelTapped) { if case .cancelConnection(let id) = command { own.cancel(id) } }
        _ = flow.handle(.connectTapped); _ = flow.handle(.retrieved([b]))
        #expect(flow.peripheral == b)
        #expect(!own.admits(a, owner: flow.peripheral), "late A discovery, characteristics and notifications are dropped")
        #expect(!own.admits(b, owner: flow.peripheral), "B is not admitted before its own connection")
        #expect(own.didConnect(b, owner: flow.peripheral) == true)
        #expect(own.admits(b, owner: flow.peripheral))
        #expect(own.ended(a) == false, "A's cancel completing is private")
        #expect(flow.peripheral == b && flow.display == .connecting)
        // A later didConnect for A (connect raced the cancel) is refused.
        #expect(own.didConnect(a, owner: flow.peripheral) == false)
        #expect(own.ended(a) == false)
    }

    // QA F1: cancel A, retry A at once, then the old disconnect arrives: the retry continues.
    @Test func immediateRetryOfTheSameControllerIgnoresTheOldDisconnect() {
        var flow = SteamControllerBluetoothFlow(authorization: .allowed, remembered: nil, userDisconnected: false)
        var own = SteamControllerBluetoothOwnership()
        _ = flow.handle(.connectTapped); _ = flow.handle(.managerState(.on, .allowed)); _ = flow.handle(.retrieved([a]))
        #expect(own.didConnect(a, owner: flow.peripheral) == true)
        for command in flow.handle(.cancelTapped) { if case .cancelConnection(let id) = command { own.cancel(id) } }
        _ = flow.handle(.connectTapped); _ = flow.handle(.retrieved([a]))
        #expect(flow.display == .connecting)
        #expect(!own.admits(a, owner: flow.peripheral), "nothing from the old connection is admitted")
        #expect(own.ended(a) == false, "the old disconnect is the cancel completing")
        #expect(flow.display == .connecting)
        #expect(own.didConnect(a, owner: flow.peripheral) == true)
        #expect(own.admits(a, owner: flow.peripheral))
        #expect(own.ended(a) == true, "a later real loss is reported")
        #expect(!own.admits(a, owner: flow.peripheral))
    }

    // QA RQ1: Disconnect then an immediate Connect of the same controller waits for the drain:
    // the dispatcher disconnects only after the writes (or the deadline), then reconnects.
    @Test func immediateRetryWaitsForTheRestoreDrain() {
        var flow = SteamControllerBluetoothFlow(authorization: .allowed, remembered: nil, userDisconnected: false)
        _ = flow.handle(.connectTapped); _ = flow.handle(.managerState(.on, .allowed)); _ = flow.handle(.retrieved([a]))
        _ = flow.handle(.firstInput(a))
        var drain = SteamControllerRestoreDrain(peripheral: a, writes: 3, now: 0)
        #expect(flow.handle(.disconnectTapped).contains(.cancelConnection(a)))
        _ = flow.handle(.connectTapped)
        #expect(flow.handle(.retrieved([a])).contains(.connect(a)))
        drain.connectRequested()          // the adapter defers this connect while draining
        #expect(!drain.finished && !drain.expired(now: 0.1), "nothing is cut short")
        drain.completed(); drain.completed()
        #expect(!drain.finished)
        drain.completed()
        #expect(drain.finished)
        #expect(drain.finish(owner: flow.peripheral) == [.cancel(a), .connect(a)], "disconnect first, then the retry")
        // A retry withdrawn (Cancel) or replaced by another controller only disconnects.
        var withdrawn = drain
        withdrawn.connectWithdrawn()
        #expect(withdrawn.finish(owner: flow.peripheral) == [.cancel(a)])
        #expect(drain.finish(owner: b) == [.cancel(a)])
        #expect(drain.finish(owner: nil) == [.cancel(a)])
    }

    // QA Q1: withdrawing or replacing a deferred retry never ends the existing drain early, and a
    // withdrawn owner never reconnects. Completion, failure and deadline each disconnect once.
    @Test func withdrawingADeferredRetryKeepsTheRestoreDrain() {
        var drains = SteamControllerRestoreDrains()
        #expect(drains.cancel(a, pendingWrites: 3, now: 0) == [.scheduleDeadline(a)])
        #expect(drains.connect(a).isEmpty, "retry deferred")
        #expect(drains.cancel(a, pendingWrites: nil, now: 0.01).isEmpty, "Cancel withdraws only the retry")
        #expect(drains.draining(a))
        #expect(drains.writeCompleted(a, owner: nil).isEmpty)
        #expect(drains.writeCompleted(a, owner: nil).isEmpty)
        #expect(drains.writeCompleted(a, owner: nil) == [.cancelDeadline(a), .disconnect(a)], "once, no reconnect")
        #expect(drains.deadline(a, owner: nil).isEmpty && drains.writeCompleted(a, owner: nil).isEmpty)

        // Replacement: the retry for A is replaced by B. A's drain keeps its disconnect until its
        // deadline; B connects at once; A never reconnects.
        var replaced = SteamControllerRestoreDrains()
        _ = replaced.cancel(a, pendingWrites: 2, now: 0)
        #expect(replaced.connect(a).isEmpty)
        #expect(replaced.cancel(a, pendingWrites: nil, now: 0.01).isEmpty)
        #expect(replaced.connect(b) == [.connect(b)], "per-controller isolation")
        #expect(replaced.deadline(a, owner: b) == [.cancelDeadline(a), .disconnect(a)])

        // A deferred retry still owned by the flow reconnects after the disconnect.
        var retried = SteamControllerRestoreDrains()
        _ = retried.cancel(a, pendingWrites: 1, now: 0)
        _ = retried.connect(a)
        #expect(retried.writeCompleted(a, owner: a) == [.cancelDeadline(a), .disconnect(a), .connect(a)])

        // No pending writes: disconnect at once. Radio reset and self-disconnect retire drains.
        var plain = SteamControllerRestoreDrains()
        #expect(plain.cancel(a, pendingWrites: 0, now: 0) == [.disconnect(a)])
        #expect(plain.cancel(b, pendingWrites: nil, now: 0) == [.disconnect(b)])
        _ = plain.cancel(a, pendingWrites: 2, now: 0)
        #expect(plain.disconnected(a) == [.cancelDeadline(a)] && !plain.draining(a))
        _ = plain.cancel(b, pendingWrites: 2, now: 0)
        #expect(plain.reset() == [.cancelDeadline(b)] && !plain.draining(b))
    }

    // QA F2: restoration is bounded: done when every write completes or fails, or at the deadline.
    @Test func restoreDrainFinishesOnCompletionsFailuresOrDeadline() {
        var drain = SteamControllerRestoreDrain(peripheral: a, writes: 3, now: 10)
        #expect(!drain.finished && !drain.expired(now: 10.4))
        drain.completed()
        drain.completed()
        #expect(!drain.finished, "a delayed write keeps the connection open")
        drain.completed()
        #expect(drain.finished)
        drain.completed()
        #expect(drain.finished)
        let stuck = SteamControllerRestoreDrain(peripheral: a, writes: 2, now: 10)
        #expect(stuck.expired(now: 10 + SteamControllerRestoreDrain.seconds), "never waits forever")
        #expect(SteamControllerRestoreDrain(peripheral: a, writes: 0, now: 0).finished)
    }

    @Test func restoreDrainDeadlineIsHalfASecond() {
        let drain = SteamControllerRestoreDrain(peripheral: a, writes: 1, now: 10)
        #expect(drain.deadline == 10.5)
        #expect(!drain.expired(now: 10.49) && drain.expired(now: 10.5))
    }
}
