import MoonlightAppleControllers
import MoonlightControllerCore

/// Records every event a session offers and answers with configurable admission.
@MainActor final class RecordingSink: ControllerSink {
    struct Arrival: Equatable { var slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation }
    struct Frame: Equatable { var slot: UInt8, slots: UInt16, state: ControllerInputState }
    struct Touch: Equatable { var slot: UInt8, touch: ControllerTouch }

    var arrivals: [Arrival] = []
    /// Accepted arrivals and states in the order they reached the client (what a host receives).
    enum Wire: Equatable { case arrival(slot: UInt8, route: ControllerDevice.Route), state(slots: UInt16) }
    var wire: [Wire] = []
    /// Accepted frames only; `offeredFrames` also has the rejected ones.
    var frames: [Frame] = []
    var offeredFrames: [Frame] = []
    var touches: [Touch] = []
    var log: [String] = []
    var releases = 0
    var cleanupFailures = 0

    var arrivalResult = ControllerDelivery.accepted
    /// Results for the next arrivals, in order, before `arrivalResult` applies again.
    var arrivalResults: [ControllerDelivery] = []
    var stateResult = ControllerDelivery.accepted
    var touchResult = ControllerDelivery.accepted
    var motionResult = ControllerDelivery.accepted
    var releaseResult = ControllerDelivery.accepted
    var onCleanupFailure: (() -> Void)?
    /// One-shot client code run inside the next arrival or state call (for example, `end()`).
    var onArrival: (() -> Void)?
    var onState: (() -> Void)?
    /// Client code run inside every touch call, after its result is recorded.
    var onTouch: ((ControllerTouch) -> Void)?
    /// Client code run inside every state call (persistent), with the offered frame.
    var onEachState: ((Frame) -> Void)?
    /// Client code run inside every motion call; a non-nil result overrides `motionResult`.
    var onMotion: ((MotionSample) -> ControllerDelivery?)?
    /// When set, an accepted motion sample is logged before `onMotion` runs (a client that
    /// records the sample, then reacts); otherwise after it.
    var motionLogsBeforeHook = false
    /// Set by a test once the client has ended its session; every later call is recorded here.
    var ended = false
    var callsAfterEnd: [String] = []

    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        if ended { callsAfterEnd.append("arrival \(slot)") }
        if let hook = onArrival { onArrival = nil; hook() }
        let result = arrivalResults.isEmpty ? arrivalResult : arrivalResults.removeFirst()
        if result.isAccepted {
            arrivals.append(.init(slot: slot, slots: slots, device: device, presentation: presentation))
            wire.append(.arrival(slot: slot, route: device.route))
        }
        return result
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        if ended { callsAfterEnd.append("state \(slot) \(slots) \(state.buttons.rawValue)") }
        if let hook = onState { onState = nil; hook() }
        onEachState?(.init(slot: slot, slots: slots, state: state))
        offeredFrames.append(.init(slot: slot, slots: slots, state: state))
        if stateResult.isAccepted {
            frames.append(.init(slot: slot, slots: slots, state: state))
            wire.append(.state(slots: slots))
        }
        return stateResult
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        if ended { callsAfterEnd.append("touch \(slot) \(touch.phase)") }
        let result = touchResult
        if result.isAccepted { touches.append(.init(slot: slot, touch: touch)) }
        onTouch?(touch)
        return result
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery {
        if ended { callsAfterEnd.append("motion \(slot)") }
        let entry = sample == .zero(.gyroscope) ? "zero-gyro \(slot)" : "motion \(slot) \(sample.sensor.rawValue) \(sample.x)"
        if motionLogsBeforeHook, onMotion != nil, self.motionResult.isAccepted {
            log.append(entry)
            _ = onMotion?(sample)
            return .accepted
        }
        let motionResult = onMotion?(sample) ?? self.motionResult
        guard motionResult.isAccepted else { log.append("rejected \(slot) \(sample.sensor.rawValue)"); return motionResult }
        log.append(entry)
        return .accepted
    }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery {
        log.append("battery \(slot) \(state.rawValue) \(percent ?? 255)"); return .accepted
    }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery {
        log.append("attributes \(slot) \(attributes.transport)"); return .accepted
    }
    func releaseHeldInput() -> ControllerDelivery { releases += 1; return releaseResult }
    func inputCleanupFailed() { cleanupFailures += 1; onCleanupFailure?() }
}

/// A 0x45 report: neutral, or A with both pads touched (left pad x from `leftPadX`).
func steamReport(active: Bool = false, leftPadX: UInt8 = 0, buttons: UInt8 = 1) -> SteamControllerReport {
    var bytes = [UInt8](repeating: 0, count: 46)
    bytes[0] = 0x45
    if active {
        bytes[2] = buttons
        bytes[4] = 0x20
        bytes[5] = 0x22
        bytes[19] = leftPadX
    }
    return bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))!
}

/// A 0x45 report with only the A button (no pad contacts).
func steamButtonReport(pressed: Bool) -> SteamControllerReport {
    var bytes = [UInt8](repeating: 0, count: 46)
    bytes[0] = 0x45
    if pressed { bytes[2] = 1 }
    return bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))!
}
