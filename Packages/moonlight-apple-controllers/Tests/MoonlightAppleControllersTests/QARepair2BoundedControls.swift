// QA's repair2 lane probe (qa-repair2-evidence/root/QARepair2BoundedControls.swift, SHA-256
// 83baa38e690002dc…), with one change: the notification characterization runs only when
// CONTROLLER_TESTS_SERIAL=1 (the serial lane of scripts/validate-controller-package.sh). Its
// no-injection case asserts that no other controller notification arrives, which a parallel
// run of this target cannot guarantee. The admission test is unchanged.
import Foundation
import GameController
import Testing
import MoonlightAppleControllers
import MoonlightControllerCore

@Suite(.serialized) @MainActor struct QARepair2BoundedControls {
    @Test func waitingControllerAfterDebtFreesTheOnlySlotNeedsAnotherNotification() async throws {
        let old = DualSenseView(), replacement = DualSenseView()
        let neighbours = (0..<3).map { _ in GCController.withExtendedGamepad() }
        let views = R2Views(); views.controllers = [old] + neighbours
        let sink = RecordingSink()
        let manager = ControllerManager(controllerProvider: { views.controllers }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let oldHandle = try #require(session.attachment(slot: 0))
        #expect(sink.arrivals.map(\.slot) == [0, 1, 2, 3])
        let surface = old.pad.surfaces[0]
        surface.state = .down; surface.position.setValueForXAxis(0, yAxis: 0)
        old.pad.valueChangedHandler?(old.pad, surface)
        sink.touchResult = .blocked
        views.controllers = [replacement] + neighbours
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: old)
        #expect(session.attachment(slot: 0) == nil && session.owesNeutralization)
        #expect(sink.arrivals.count == 4 && replacement.pad.valueChangedHandler == nil)
        // The real connect event occurs while the old end is still blocked too.
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: replacement)
        #expect(session.attachment(slot: 0) == nil && replacement.pad.valueChangedHandler == nil)
        sink.touchResult = .accepted
        _ = session.retryOwedNeutralization()
        await drainMain()
        try await Task.sleep(for: .milliseconds(20))
        print("QA r2 capacity afterDebt arrivals=\(sink.arrivals.map(\.slot)) slot0=\(String(describing: session.attachment(slot: 0))) newHandler=\(replacement.pad.valueChangedHandler != nil) owed=\(session.owesNeutralization) failure=\(sink.cleanupFailures)")
        // Contract: a discovered waiting replacement must continue once its only slot frees.
        #expect(sink.arrivals.count == 5 && session.attachment(slot: 0) != nil
                && replacement.pad.valueChangedHandler != nil && !session.owesNeutralization)
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: replacement)
        let newHandle = try #require(session.attachment(slot: 0))
        #expect(newHandle != oldHandle && sink.arrivals.map(\.slot) == [0, 1, 2, 3, 0])
        #expect(session.feedback(to: oldHandle, .rumble(low: 0, high: 0)) == .detached)
        let newSurface = replacement.pad.surfaces[0]
        newSurface.state = .down; newSurface.position.setValueForXAxis(0, yAxis: 0)
        replacement.pad.valueChangedHandler?(replacement.pad, newSurface)
        #expect(sink.touches.last?.slot == 0 && sink.touches.last?.touch.phase == .began)
        print("QA r2 capacity afterNotification arrivals=\(sink.arrivals.map(\.slot)) newHandler=\(replacement.pad.valueChangedHandler != nil) touch=\(String(describing: sink.touches.last?.touch.phase))")
        session.end()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CONTROLLER_TESTS_SERIAL"] == "1"), arguments: [false, true])
    func aControllerNotificationCanConsumeTheTakeoverTestsOneShotStateHookEarly(injectNotification: Bool) async throws {
        let view = R2SteamView(), sink = RecordingSink(), source = FakeNativeSource()
        source.completeStopsImmediately = true
        let manager = ControllerManager(controllerProvider: { [view] }, neutralizationRetryDelays: [5])
        var nativeHandles: [ControllerAttachment] = []
        manager.onEvent = { event in
            if case .attached(_, let device, let handle) = event, device.route == .nativeSteam(.usb) { nativeHandles.append(handle) }
        }
        let session = manager.begin(sink: sink, presentation: { _ in SteamPresentations.steam },
                                    nativeSource: { publish in source.publish = publish; return source })
        // The Steam view plays through GameController once the native route says it cannot
        // claim it (MR22: never before); the link connecting below takes it over as before.
        session.transportReady()
        source.send(.accessDenied(inputMonitoringGranted: true))
        await drainMain()
        let genericHandle = try #require(session.attachment(slot: 0))
        var snapshots: [(genericPresent: Bool, nativeCount: Int, lastMask: UInt16?)] = []
        sink.onState = {
            snapshots.append((session.attachment(slot: 0) == genericHandle, nativeHandles.count, sink.frames.last?.slots))
            session.pause()
            source.send(.input(1, steamButtonReport(pressed: true)))
            session.resume()
        }
        source.send(.connected(1, .init(transport: .usb)))
        source.send(.input(1, steamButtonReport(pressed: false)))
        if injectNotification {
            NotificationCenter.default.post(name: .GCControllerDidConnect, object: view)
            #expect(snapshots.count == 1 && snapshots.first?.genericPresent == true)
        }
        await drainMain()
        #expect(snapshots.count == 1 && snapshots[0].genericPresent == injectNotification)
        #expect(snapshots[0].nativeCount == 0)
        print("QA r2 controlledNotification inject=\(injectNotification) callbackGenericPresent=\(snapshots[0].genericPresent) nativeCount=\(snapshots[0].nativeCount) resumes=\(source.resumes) nativeAttachments=\(nativeHandles.count)")
        session.end(); await session.waitUntilQuiescent()
    }
}

@MainActor private final class R2Views { var controllers: [GCController] = [] }
private final class R2SteamView: GCController {
    private let backing = GCController.withExtendedGamepad()
    override var vendorName: String? { "Steam Controller" }
    override var extendedGamepad: GCExtendedGamepad? { backing.extendedGamepad }
}
