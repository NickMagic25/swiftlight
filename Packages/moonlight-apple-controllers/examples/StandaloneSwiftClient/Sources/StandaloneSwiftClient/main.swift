import Foundation
import GameController
import MoonlightAppleControllers
import MoonlightControllerCore

// An independent client of the package, using only its public API. Each check compares
// with an expected value written here from the package's documented mappings, so it shows
// the API behaves as documented in this process. Snapshot gamepads, an in-memory GATT and an
// injected native source stand in for devices: no hardware behaviour is checked or claimed.
var failures = 0
@MainActor func check(_ condition: Bool, _ message: String) {
    print((condition ? "PASS " : "FAIL ") + message)
    if !condition { failures += 1 }
}

// MARK: Held-input admission through the Apple adapter

let pad = GCController.withExtendedGamepad().extendedGamepad!
pad.buttonA.setValue(1)
pad.rightTrigger.setValue(1)
var admission = ControllerInputState.Admission(held: ExtendedGamepadInput.state(pad))
check(admission.admit(ExtendedGamepadInput.state(pad)) == .neutral, "controls held at acquisition are not replayed")

pad.buttonB.setValue(1)
pad.leftThumbstick.setValueForXAxis(0.5, yAxis: 0)
let fresh = admission.admit(ExtendedGamepadInput.state(pad))
check(fresh.buttons == [.b] && fresh.leftX == 16383 && fresh.rightTrigger == 0,
      "a fresh press and stick move pass while held controls stay filtered")

pad.buttonA.setValue(0); pad.buttonB.setValue(0); pad.rightTrigger.setValue(0)
pad.leftThumbstick.setValueForXAxis(0, yAxis: 0)
_ = admission.admit(ExtendedGamepadInput.state(pad))
pad.buttonA.setValue(1)
pad.rightTrigger.setValue(0.5)
let again = admission.admit(ExtendedGamepadInput.state(pad))
check(again.buttons == [.a] && again.rightTrigger == 127, "a control released after acquisition works on its next press")
check(again.buttons.rawValue == 0x1000, "button raw values are the GameStream bits a transport carries")

// MARK: Steam Controller state report (0x45, as delivered over USB/puck)

var bytes = [UInt8](repeating: 0, count: 46)
bytes[0] = 0x45
bytes[2] = 0x81; bytes[4] = 0x20; bytes[5] = 0x26   // A, upper-right grip, both pad touches, left pad click, left grip touch
@MainActor func setWord(_ offset: Int, _ value: UInt16) { bytes[offset] = UInt8(truncatingIfNeeded: value); bytes[offset + 1] = UInt8(value >> 8) }
setWord(6, 32767); setWord(8, 48); setWord(10, 12); setWord(12, 24); setWord(14, 0x8000); setWord(16, 32767)
for (i, value) in [UInt16(0x4000), 0xc000, 0x4000, 0x8000, 0x8000, 0xffff].enumerated() { setWord(18 + 2 * i, value) }
let report = bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))
check(report?.state.buttons.rawValue == 0x04511000, "report buttons map Valve bits to GameStream bits (0x04511000)")
check(report?.state.leftTrigger == 255 && report?.state.rightTrigger == 0, "left trigger 255 and right trigger below its threshold reads 0")
check(report?.state.leftX == 0 && report?.state.rightX == -32767 && report?.state.rightY == 32767,
      "a small left stick is centred and the right stick is at full deflection")
let left = report?.leftPad, right = report?.rightPad
check(left?.x == 0.75 && left?.y == 0.75 && left?.pressure == 0.5 && right?.x == 0 && right?.y == 1 && right?.pressure == 1,
      "both pad contacts carry position and pressure")
check(Array(bytes.prefix(45)).withUnsafeBufferPointer(SteamControllerReport.init(bytes:)) == nil, "a truncated report is rejected")

// MARK: Motion rate gate

var gate = MotionRateGate()
let gyro = MotionSample(sensor: .gyroscope, x: 1, y: 2, z: 3)
check(!gate.admit(gyro, nowMs: 0), "no motion before the host requests a rate")
gate.setRate(.gyroscope, hz: 250)   // 4 ms period
let moved = MotionSample(sensor: .gyroscope, x: 4, y: 5, z: 6)
check(gate.admit(gyro, nowMs: 100) && !gate.admit(moved, nowMs: 103) && gate.admit(moved, nowMs: 104),
      "250 Hz admits one sample per 4 ms")
check(!gate.admit(moved, nowMs: 200), "an unchanged sample is not sent again")
check(!gate.admit(MotionSample(sensor: .accelerometer, x: 0, y: 9.8, z: 0), nowMs: 200), "the accelerometer stays off until requested")

// MARK: Bounded output: a stop replaces a queued rumble and survives a failed write

var queue = SteamControllerOutputQueue()
let stop = SteamHapticReport.rumbleReport(low: 0, high: 0)
check(queue.haptic(SteamHapticReport.rumbleReport(low: 100, high: 200), nowMs: 0) && queue.haptic(stop, nowMs: 0),
      "rumble and stop reports are accepted")
check(queue.outputs.map(\.data) == [stop], "the stop replaces the queued rumble")
check(!queue.haptic([0x80, 1, 2], nowMs: 0), "a malformed haptic report is rejected")
if let write = queue.next(nowMs: 0) {
    check(queue.finished(write, success: false, nowMs: 0) == .failed && queue.next(nowMs: 39) == nil, "a failed stop backs off 40 ms")
    check(queue.next(nowMs: 40)?.data == stop, "the failed stop is retried, not dropped")
} else {
    check(false, "the stop is written first")
}

// MARK: Restore drain before disconnect

let peripheral = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!
var drains = SteamControllerRestoreDrains()
check(drains.cancel(peripheral, pendingWrites: 2, now: 0) == [.scheduleDeadline(peripheral)], "a cancel with pending restore writes drains first")
check(drains.connect(peripheral) == [] && drains.writeCompleted(peripheral, owner: peripheral) == [],
      "a retry waits for the drain")
check(drains.writeCompleted(peripheral, owner: peripheral) == [.cancelDeadline(peripheral), .disconnect(peripheral), .connect(peripheral)],
      "after the last write: disconnect, then the deferred retry")
_ = drains.cancel(peripheral, pendingWrites: 1, now: 10)
check(drains.deadline(peripheral, owner: nil) == [.cancelDeadline(peripheral), .disconnect(peripheral)],
      "a stuck drain disconnects at its deadline without a retry nobody owns")

// MARK: Bluetooth LE link

final class MemoryGATT: SteamControllerGATT {
    var features: [[UInt8]] = [], outputs: [UInt8] = []
    func writeFeature(_ bytes: [UInt8]) { features.append(bytes) }
    func readFeature() {}
    func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool { outputs.append(reportID); return true }
}
let gatt = MemoryGATT()
var events: [SteamControllerLinkEvent] = []
let link = SteamControllerBLELink(connectionID: 7, gatt: gatt, now: 0) { events.append($0) }
link.notified(reportID: 0x45, payload: Array(bytes.dropFirst()), now: 1)
check(events.count == 2 && events[0] == .connected(7, transport: .bluetooth, reportsBattery: false)
      && events[1] == .input(7, report!), "the first notification connects, then delivers the same report")
check(gatt.features == [Array(SteamControllerSettings.link(active: true, motion: true).dropFirst())], "the link configures the controller")
check(link.restore() == SteamHapticReport.stopAll.count + 1 && gatt.outputs == SteamHapticReport.stopAll.map { $0[0] }
      && gatt.features.last == Array(SteamControllerSettings.link(active: false, motion: true).dropFirst()),
      "restore stops every engine and returns lizard mode, counting its writes")
check(link.haptic(stop, now: 2) == .retire, "a restored link accepts no more output")

// MARK: A controller session with the client's own source and sink

/// The client's transport: it records what reaches it and admits everything.
@MainActor final class ExampleSink: ControllerSink {
    var arrivals: [(slot: UInt8, device: ControllerDevice, presentation: ControllerPresentation)] = []
    var states: [ControllerInputState] = []
    var releases = 0
    /// While true, the client's queue is full: states are refused.
    var blockStates = false
    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        arrivals.append((slot, device, presentation)); return .accepted
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        if blockStates { return .blocked }
        states.append(state); return .accepted
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery { .accepted }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery { .accepted }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery { .accepted }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery { .accepted }
    func releaseHeldInput() -> ControllerDelivery { releases += 1; return .accepted }
    func inputCleanupFailed() {}
}

/// A native source on its own queue, as a real one is. It completes `stop` there, after its
/// own cleanup.
final class ExampleSource: NativeSteamControllerSource, @unchecked Sendable {
    let queue = DispatchQueue(label: "example.native-source")
    var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
    var starts = 0, rumbles: [UInt16] = [], resumedEpochs: [UInt64] = []
    var last: SteamControllerReport?
    func send(_ event: NativeSteamControllerEvent) {
        queue.sync { if case .input(_, let report) = event { last = report }; publish?(event) }
    }
    func start() { starts += 1 }
    func stop(completion: @escaping @Sendable () -> Void) { queue.async { self.publish = nil; completion() } }
    func rumble(id: UInt64, low: UInt16, high: UInt16) { rumbles.append(low) }
    func haptic(id: UInt64, report: [UInt8]) {}
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) {}
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) {}
    func resumeInput(epoch: UInt64) {
        queue.sync { resumedEpochs.append(epoch); if let last { publish?(.baseline(1, last, epoch: epoch)) } }
    }
}

@MainActor func settle() async {
    for _ in 0..<3 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
}
@MainActor func steamState(a: Bool) -> SteamControllerReport {
    var bytes = [UInt8](repeating: 0, count: 46)
    bytes[0] = 0x45
    if a { bytes[2] = 0x01 }
    return bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))!
}

var looked = 0
let manager = ControllerManager(controllerProvider: { looked += 1; return [] })
check(looked == 0, "constructing a manager observes nothing and starts no native capture")
let sink = ExampleSink(), source = ExampleSource()
// The client decides how a controller is presented: here, face buttons only, no touch or motion.
let session = manager.begin(sink: sink, presentation: { device in
    ControllerPresentation(buttons: device.buttons.intersection([.a, .b, .x, .y]))
}, nativeSource: { publish in source.publish = publish; return source })
check(source.starts == 0, "the native source waits for the client's transport")
session.transportReady()
check(source.starts == 1, "transport readiness starts the injected source once")

source.send(.connected(1, NativeSteamControllerLink(transport: .usb)))
source.send(.input(1, steamState(a: false)))
source.send(.input(1, steamState(a: true)))
await settle()
check(sink.arrivals.count == 1 && sink.arrivals[0].device.route == .nativeSteam(.usb)
      && sink.arrivals[0].device.kind == .steamController && sink.arrivals[0].presentation.touch == .none,
      "a native controller arrives with its physical identity and the client's presentation")
check(sink.states.last?.buttons == [.a], "a fresh press reaches the client's sink")
check(session.feedback(slot: 0, .rumble(low: 7, high: 0)) == .accepted(.nativeSteam(connection: 1)) && source.rumbles == [7],
      "host feedback is routed to the native link that owns the slot")
let attachment = session.attachment(slot: 0)
check(attachment != nil && session.feedback(to: attachment!, .rumble(low: 0, high: 0)) == .accepted(.nativeSteam(connection: 1)),
      "feedback can be addressed to the attachment instead of its recyclable slot")
check(session.feedback(slot: 0, .steamSettings(command: 0x87, triples: [20, 1, 0])) == .unsupported
      && session.feedback(slot: 0, .steamHaptic([0x80])) == .invalid,
      "a settings write a USB link cannot carry, or a malformed haptic report, is not reported as accepted")
check(session.feedback(slot: 0, .triggerRumble(left: 1, right: 1)) == .unsupported
      && !sink.arrivals[0].device.features.contains(.triggerRumble),
      "trigger rumble is refused where the route reports no trigger actuators")
check(session.feedback(slot: 0, .light(red: 255, green: 0, blue: 0)) == .unsupported
      && session.feedback(slot: 0, .adaptiveTriggers(left: .off, right: nil)) == .unsupported
      && sink.arrivals[0].device.features.isDisjoint(with: [.light, .adaptiveTriggers, .touchSurface]),
      "light and adaptive triggers are refused where the route reports neither")
// A host's DualSense weapon effect, zone 2 to zone 6 at strength 5, decoded by the public API.
check(AdaptiveTriggerEffect.dualSense(type: 0x25, payload: [0x44, 0, 0x04, 0, 0, 0, 0, 0, 0, 0])
        == .effect(.weapon(start: Float(2) / 9, end: Float(6) / 9, strength: 0.625))
      && AdaptiveTriggerEffect.dualSense(type: 0x22, payload: [UInt8](repeating: 0, count: 10)) == .unsupported(type: 0x22),
      "DualSense trigger effects decode exactly, and ones without an equivalent are not approximated")

sink.blockStates = true
source.send(.input(1, steamState(a: false)))
await settle()
sink.blockStates = false
try? await Task.sleep(for: .milliseconds(200))
check(sink.states.last == .neutral, "a release the client's queue refused is offered again without another report")

session.pause()
check(sink.states.last == .neutral && sink.releases == 1, "a pause neutralizes the slot and asks the client to release held input")
source.send(.input(1, steamState(a: true)))
await settle()
check(sink.states.last == .neutral, "no input reaches the sink while paused")
session.resume()
await settle()
source.send(.input(1, steamState(a: true)))
await settle()
check(sink.states.last == .neutral, "a control held through the pause stays filtered after resume")
source.send(.input(1, steamState(a: false)))
source.send(.input(1, steamState(a: true)))
await settle()
check(sink.states.last?.buttons == [.a], "its next fresh press works")

session.end()
check(!session.isActive && !session.isQuiescent, "ending closes the session at once; the source cleans up on its own queue")
await session.waitUntilQuiescent()
check(session.isQuiescent && sink.states.last == .neutral, "quiescence follows the source's cleanup; the slot was released")
source.send(.input(1, steamState(a: true)))
await settle()
check(sink.states.last == .neutral, "a stopped source can no longer reach the client")
check(session.feedback(to: attachment!, .rumble(low: 1, high: 1)) == .ended, "an ended session takes no feedback")

print(failures == 0 ? "StandaloneSwiftClient: all checks passed" : "StandaloneSwiftClient: \(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
