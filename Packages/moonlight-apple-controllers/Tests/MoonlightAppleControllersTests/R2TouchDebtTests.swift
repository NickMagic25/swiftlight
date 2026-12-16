import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

@MainActor private final class R2TouchSink: ControllerSink {
    var touchResult=ControllerDelivery.accepted
    var stateResult=ControllerDelivery.accepted
    var offered:[ControllerTouch]=[], accepted:[ControllerTouch]=[]
    var frames:[(mask:UInt16,state:ControllerInputState)]=[]
    var contacts:Set<UInt32>=[]
    var failures=0
    func arrival(slot:UInt8,slots:UInt16,device:ControllerDevice,presentation:ControllerPresentation)->ControllerDelivery { .accepted }
    func state(slot:UInt8,slots:UInt16,_ state:ControllerInputState)->ControllerDelivery {
        if stateResult.isAccepted { frames.append((slots,state)) }
        return stateResult
    }
    func touch(slot:UInt8,_ touch:ControllerTouch)->ControllerDelivery {
        offered.append(touch)
        if touchResult.isAccepted {
            accepted.append(touch)
            if touch.phase == .ended { contacts.remove(touch.finger) } else { contacts.insert(touch.finger) }
        }
        return touchResult
    }
    func motion(slot:UInt8,_ sample:MotionSample)->ControllerDelivery { .accepted }
    func battery(slot:UInt8,state:ControllerBatteryState,percent:UInt8?)->ControllerDelivery { .accepted }
    func steamAttributes(slot:UInt8,_ attributes:SteamControllerAttributes)->ControllerDelivery { .accepted }
    func releaseHeldInput()->ControllerDelivery { .accepted }
    func inputCleanupFailed() { failures+=1 }
}

@Suite(.serialized) @MainActor struct R2TouchDebtTests {
    private func update(_ view:DualSenseView,down:Bool) {
        let surface=view.pad.surfaces[0]
        let handler=view.pad.valueChangedHandler
        view.pad.valueChangedHandler=nil
        surface.state=down ? .down : .up
        surface.position.setValueForXAxis(0.5,yAxis:0.5)
        view.pad.valueChangedHandler=handler
        handler?(view.pad,surface)
    }
    // A refused departure state has not removed the device on the host. Its independently
    // recoverable touch-end offer must remain owned while that removal is still blocked.
    @Test(arguments:[false,true])
    func aRefusedTouchEndCanRecoverWhileRemovalIsStillBlocked(depart:Bool) async throws {
        let view=DualSenseView()
        var connected:[GCController]=[view]
        let sink=R2TouchSink()
        let manager=ControllerManager(controllerProvider:{ connected },neutralizationRetryDelays:[0.005,0.005])
        let session=manager.begin(sink:sink)
        update(view,down:true)
        #expect(sink.contacts == [0])
        sink.touchResult = .blocked
        if depart {
            sink.stateResult = .blocked
            connected=[]
            NotificationCenter.default.post(name:.GCControllerDidDisconnect,object:view)
        } else { update(view,down:false) }
        #expect(sink.offered.filter { $0.phase == .ended }.count == 1)
        #expect(sink.contacts == [0])
        sink.touchResult = .accepted
        session.retryOwedNeutralization()
        try await Task.sleep(for:.milliseconds(40))
        print("R2 touch debt depart=\(depart) endOffers=\(sink.offered.filter { $0.phase == .ended }.count) acceptedEnds=\(sink.accepted.filter { $0.phase == .ended }.count) hostContacts=\(sink.contacts.sorted()) acceptedMask=\(String(describing:sink.frames.last?.mask)) owed=\(session.owesNeutralization) failures=\(sink.failures)")
        #expect(sink.accepted.filter { $0.phase == .ended }.count == 1,
                "contact cleanup remains independently owed until accepted while removal has not been admitted")
        #expect(sink.contacts.isEmpty)
        if depart { #expect(sink.frames.last?.mask == 1,"the host has not accepted a smaller mask") }
        else { #expect(!session.owesNeutralization && sink.failures == 0) }
        sink.stateResult = .accepted
        session.end()
    }
}
