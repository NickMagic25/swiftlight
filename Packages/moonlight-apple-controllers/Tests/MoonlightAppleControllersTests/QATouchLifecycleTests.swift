import Foundation
import GameController
import Testing
import MoonlightAppleControllers
import MoonlightControllerCore

// Public package imports only. Fixed admission is recorded BEFORE a reaction, so
// a reentrant action never changes whether the triggering call was accepted.
@Suite(.serialized) @MainActor struct QATouchLifecycleTests {
    enum Completion: String, CaseIterable { case retry, end, replace }
    enum Reaction: String, CaseIterable { case pause, end, disconnect, replace }
    private func contact(_ view: DualSenseView, finger: Int = 0, x: Float = 0, y: Float = 0, down: Bool = true) {
        let surface = view.pad.surfaces[finger]
        surface.state = down ? (surface.state == .up ? .down : .moving) : .up
        surface.position.setValueForXAxis(x, yAxis: y)
        view.pad.valueChangedHandler?(view.pad, surface)
    }

    @Test(arguments: Completion.allCases)
    func refusedDepartureEndsSurviveUntilTheirOwnerCanAcceptThem(completion: Completion) throws {
        let view = DualSenseView(), views = QAViews()
        views.controllers = [view]
        let sink = QATouchSink(), nextSink = QATouchSink()
        let manager = ControllerManager(controllerProvider: { views.controllers }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let old = try #require(session.attachment(slot: 0))
        contact(view, finger: 0, x: -0.5, y: 0.5)
        contact(view, finger: 1, x: 0.5, y: -0.5)
        #expect(sink.held == [0, 1])
        sink.rejectEnds = true; sink.rejectStates = true
        views.controllers = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(sink.held == [0, 1] && session.owesNeutralization)
        #expect(session.feedback(to: old, .rumble(low: 0, high: 0)) == .detached)
        sink.rejectEnds = false; sink.rejectStates = false
        var replacement: ControllerSession?
        switch completion {
        case .retry: _ = session.retryOwedNeutralization()
        case .end: session.end()
        case .replace:
            let next = DualSenseView(); views.controllers = [next]
            replacement = manager.begin(sink: nextSink)
        }
        let accepted = sink.acceptedTouches.map { "\($0.finger):\($0.phase)" }
        print("QA departure completion=\(completion.rawValue) accepted=\(accepted) offered=\(sink.log) held=\(sink.held.sorted()) owed=\(session.owesNeutralization) newTouches=\(nextSink.acceptedTouches.count)")
        #expect(sink.acceptedTouches.map(\.phase) == [.began, .began, .ended, .ended], "both refused ends remain this client's debt")
        #expect(sink.held.isEmpty, "an accepted removal state cannot establish that explicit ends were accepted")
        #expect(nextSink.acceptedTouches.isEmpty, "old contact debt never reaches a new sink")
        replacement?.end(); session.end()
    }

    @Test(arguments: Reaction.allCases)
    func anAcceptedFirstBeginGetsItsEndAfterReentrantOwnershipChange(reaction: Reaction) throws {
        let view = DualSenseView(), views = QAViews(); views.controllers = [view]
        let sink = QATouchSink(), nextSink = QATouchSink()
        let manager = ControllerManager(controllerProvider: { views.controllers }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        var replacement: ControllerSession?
        sink.once = {
            switch reaction {
            case .pause: session.pause()
            case .end: session.end()
            case .disconnect:
                views.controllers = []
                NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
            case .replace: replacement = manager.begin(sink: nextSink)
            }
        }
        contact(view)
        print("QA accepted-first reaction=\(reaction.rawValue) phases=\(sink.acceptedTouches.map(\.phase)) held=\(sink.held.sorted()) new=\(nextSink.acceptedTouches.count)")
        #expect(sink.acceptedTouches.map(\.phase) == [.began, .ended])
        #expect(sink.held.isEmpty && nextSink.acceptedTouches.isEmpty)
        replacement?.end(); session.end()
    }

    @Test func refusedPauseEndsRetryAndFreshContactsWorkAfterLift() throws {
        let view = DualSenseView(), sink = QATouchSink()
        let manager = ControllerManager(controllerProvider: { [view] }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let stale = try #require(view.pad.valueChangedHandler)
        contact(view, finger: 0); contact(view, finger: 1, x: 0.5, y: -0.5)
        sink.rejectEnds = true
        session.pause()
        #expect(session.owesNeutralization && sink.held == [0, 1])
        sink.rejectEnds = false
        _ = session.retryOwedNeutralization()
        #expect(!session.owesNeutralization && sink.held.isEmpty)
        session.resume()
        let count = sink.acceptedTouches.count
        stale(view.pad, view.pad.surfaces[0])
        contact(view, finger: 0, x: 0.2, y: 0.3)
        #expect(sink.acceptedTouches.count == count, "stale callback and held current contact remain suppressed")
        contact(view, finger: 0, down: false); contact(view, finger: 1, down: false)
        contact(view, finger: 0)
        #expect(sink.acceptedTouches.last == ControllerTouch(phase: .began, surface: 0, finger: 0, x: 0.5, y: 0.5, pressure: 1))
        session.end()
        #expect(sink.held.isEmpty)
        print("QA pause retry phases=\(sink.acceptedTouches.map(\.phase))")
    }

    @Test func locationOnlyProfileHasClickButNoContactsAndClickHeldAdmissionIsFiltered() throws {
        let view = DualSenseView(touchSurfaces: false), sink = QATouchSink()
        view.pad.touchpadButton.setValue(1)
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: sink)
        let device = try #require(sink.devices.first)
        #expect(device.buttons.rawValue & 0x100000 == 0x100000)
        #expect(!device.features.contains(.touchSurface) && sink.presentations.first?.touch == ControllerPresentation.Touch.none)
        #expect(sink.frames.last?.state.buttons.rawValue == 0)
        view.pad.touchpadPrimary.setValueForXAxis(0.5, yAxis: -0.5)
        view.pad.valueChangedHandler?(view.pad, view.pad.touchpadPrimary)
        #expect(sink.acceptedTouches.isEmpty)
        for value: Float in [0, 1, 0] {
            view.pad.touchpadButton.setValue(value)
            view.pad.valueChangedHandler?(view.pad, view.pad.touchpadButton)
            #expect(sink.frames.last?.state.buttons.rawValue == (value == 1 ? 0x100000 : 0))
        }
        session.end()
        print("QA location-only feature=\(device.features.rawValue) contacts=\(sink.acceptedTouches.count)")
    }
}

@MainActor private final class QAViews { var controllers: [GCController] = [] }
@MainActor private final class QATouchSink: ControllerSink {
    struct Frame { let slot: UInt8; let mask: UInt16; let state: ControllerInputState }
    var frames: [Frame] = [], devices: [ControllerDevice] = [], presentations: [ControllerPresentation] = []
    var acceptedTouches: [ControllerTouch] = [], held: Set<UInt32> = [], log: [String] = []
    var rejectEnds = false, rejectStates = false
    var once: (() -> Void)?
    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        devices.append(device); presentations.append(presentation); return .accepted
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        let status = rejectStates ? "blocked" : "accepted"
        log.append("state\(slot):mask\(slots):\(status)")
        if rejectStates { return .blocked }
        frames.append(.init(slot: slot, mask: slots, state: state)); return .accepted
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        let result: ControllerDelivery = rejectEnds && touch.phase == .ended ? .blocked : .accepted
        log.append("touch\(slot):\(touch.finger):\(touch.phase):\(result)")
        if result.isAccepted {
            acceptedTouches.append(touch)
            if touch.phase == .ended { held.remove(touch.finger) } else { held.insert(touch.finger) }
        }
        if let hook = once { once = nil; hook() }
        return result
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery { .accepted }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
    func releaseHeldInput() -> ControllerDelivery { held.isEmpty ? .accepted : .blocked }
    func inputCleanupFailed() { log.append("cleanup-failed") }
}
