import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

@MainActor private final class ReuseTouchSink: ControllerSink {
    var rejectEnds = false
    var held: [UInt8: Set<UInt32>] = [:]
    var touches: [(UInt8, ControllerTouch)] = []
    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery { .accepted }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery { .accepted }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        if rejectEnds && touch.phase == .ended { return .blocked }
        touches.append((slot, touch))
        if touch.phase == .ended { held[slot, default: []].remove(touch.finger) }
        else { held[slot, default: []].insert(touch.finger) }
        return .accepted
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery { .accepted }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
    func releaseHeldInput() -> ControllerDelivery { .accepted }
    func inputCleanupFailed() {}
}

@Suite(.serialized) @MainActor struct R2RepairTouchReuseTests {
    private func down(_ view: DualSenseView) {
        let pad = view.pad, surface = view.pad.surfaces[0]
        let handler = pad.valueChangedHandler
        pad.valueChangedHandler = nil
        surface.state = .down
        surface.position.setValueForXAxis(0.5, yAxis: 0.5)
        pad.valueChangedHandler = handler
        handler?(pad, surface)
    }
    @Test(arguments: [false, true])
    func aDepartedContactCannotEndALaterAttachmentsContact(rejectedOldEnd: Bool) throws {
        let old = DualSenseView(), next = DualSenseView()
        var connected: [GCController] = [old]
        let sink = ReuseTouchSink()
        let manager = ControllerManager(controllerProvider: { connected }, neutralizationRetryDelays: [5])
        let session = manager.begin(sink: sink)
        let oldAttachment = try #require(session.attachment(slot: 0))
        down(old)
        #expect(sink.held[0] == [0])
        sink.rejectEnds = rejectedOldEnd
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: old)
        connected = [next]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: next)
        let currentIndex = try #require((0..<4).first { session.attachment(slot: $0) != nil })
        let currentSlot = UInt8(currentIndex)
        #expect(session.attachment(slot: currentIndex) != oldAttachment)
        down(next)
        #expect(sink.held[currentSlot] == [0])
        sink.rejectEnds = false
        session.retryOwedNeutralization()
        // The new attachment still has its finger down; repeat its current sample.
        down(next)
        let trace = sink.touches.map { "\($0.0):\($0.1.phase)" }
        print("R2 touch reuse rejectedOldEnd=\(rejectedOldEnd) currentSlot=\(currentSlot) currentHeld=\(sink.held[currentSlot,default:[]].sorted()) events=\(trace) owed=\(session.owesNeutralization)")
        #expect(sink.held[currentSlot] == [0],
                "an old attachment's retry must not release a later attachment's live contact")
        session.end()
    }
}
