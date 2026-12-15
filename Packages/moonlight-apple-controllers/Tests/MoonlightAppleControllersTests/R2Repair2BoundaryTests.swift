// Admission case extracted from R2's repair2 boundary probe (embedded in
// switch-dualsense-repair2-review-r2.md, SHA-256 aaa848a26cd1cb40…). Its second case, a factory
// mock returning one engine from two factory calls, is outside the production factory contract
// (excluded by the lead) and is run only in the unchanged-file lane. Nothing else is changed.
import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

@Suite(.serialized) @MainActor struct R2Repair2BoundaryTests {
    private func down(_ view: DualSenseView) {
        let pad=view.pad, surface=view.pad.surfaces[0]
        let handler=pad.valueChangedHandler
        pad.valueChangedHandler=nil
        surface.state = .down
        surface.position.setValueForXAxis(0.5,yAxis:0.5)
        pad.valueChangedHandler=handler
        handler?(pad,surface)
    }

    // A connected controller waits behind contact debt. Accepting all old ends should
    // make it usable without fabricating another physical connect notification.
    @Test(arguments:[3,4])
    func admittingAControllerResumesAfterItsBlockingContactDebtSettles(oldCount:Int) async throws {
        let old=(0..<oldCount).map { _ in DualSenseView() }, next=DualSenseView()
        var connected:[GCController]=old
        let sink=RecordingSink()
        let manager=ControllerManager(controllerProvider:{ connected },neutralizationRetryDelays:[5])
        let session=manager.begin(sink:sink)
        for view in old { down(view) }
        #expect(sink.touches.filter { $0.touch.phase == .began }.count == oldCount)
        sink.touchResult = .blocked
        connected=[]
        NotificationCenter.default.post(name:.GCControllerDidDisconnect,object:old[0])
        #expect(session.owesNeutralization)
        connected=[next]
        NotificationCenter.default.post(name:.GCControllerDidConnect,object:next)
        let before=(0..<4).filter { session.attachment(slot:$0) != nil }
        sink.touchResult = .accepted
        session.retryOwedNeutralization()
        try await Task.sleep(for:.milliseconds(30))
        let after=(0..<4).filter { session.attachment(slot:$0) != nil }
        print("R2 repair2 debt capacity=\(oldCount) before=\(before) after=\(after) acceptedEnds=\(sink.touches.filter { $0.touch.phase == .ended }.count) owed=\(session.owesNeutralization) handlerInstalled=\(next.pad.valueChangedHandler != nil)")
        #expect(!session.owesNeutralization)
        #expect(sink.touches.filter { $0.touch.phase == .ended }.count == oldCount)
        #expect(after.count == 1,"a still-connected controller must be admitted after its blocking debt settles")
        #expect(next.pad.valueChangedHandler != nil)
        session.end()
    }
}
