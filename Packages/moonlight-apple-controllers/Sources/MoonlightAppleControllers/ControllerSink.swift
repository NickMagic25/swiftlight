import Foundation
import MoonlightControllerCore

/// A consumer's transport for one controller session, called on the main actor. Each call
/// offers one event and reports whether the consumer's queue took it. Calls are short and
/// never block on the network.
///
/// `slot` is the controller's stable index for the session (0...15); `slots` is the bitmask of
/// every attached slot after the event. Only a slot whose arrival the consumer accepted is in
/// `slots` or receives events. A slot leaves the session by a neutral `state` whose `slots` no
/// longer includes it. Host wire encoding is the consumer's.
///
/// Calls never overlap: the sink is not called again while one of its calls is running. From
/// inside a call a consumer may pause, resume or end the session, begin another, request
/// feedback (including a rate) or ask for a retry. That action takes effect at once (admission,
/// the epoch, retirement of the session and its attachments), but any delivery it needs (a
/// neutral state, a gyro zero, a removal, an arrival, the final releases) is offered only after
/// the running call has returned and its result has been recorded, from the state current then.
/// So that cleanup always follows the event the call was offering, whether the consumer took
/// that event before or after it acted. Until then `owesNeutralization` may read true, and
/// `retryOwedNeutralization()` offers nothing itself. A delivery that waited this way is not a
/// rejection: it never starts or spends the bounded retry.
///
/// A consumer may end the session from any of these calls; nothing further reaches it from the
/// ended session except the final releases `end()` offers, and the session is quiescent only
/// after they have been offered. They cover everything this sink may still hold, including
/// what it accepted in the call that ended the session (an arrival, a moving gyro) and every
/// removal still owed to it, and they never reach a sink of a later session.
@MainActor public protocol ControllerSink: AnyObject {
    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery
    /// The consumer's own release of everything its transport still holds for this session
    /// (input it accepted, its own retained zeros). Not accepted while it still owes some.
    func releaseHeldInput() -> ControllerDelivery
    /// Input could not be neutralized within the bounded retry. Called at most once per
    /// session; the consumer decides how to end its stream.
    func inputCleanupFailed()
}

/// Host feedback addressed to one session slot.
public enum ControllerFeedback: Sendable, Equatable {
    /// Standard two-motor rumble, 0...65535 each; zero for both stops it.
    case rumble(low: UInt16, high: UInt16)
    /// Rumble in the left and right triggers, 0...65535 each; zero for both stops it. Only a
    /// controller whose route reports trigger actuators (`ControllerDevice.Features.triggerRumble`)
    /// performs it.
    case triggerRumble(left: UInt16, right: UInt16)
    /// A Valve native haptic output report (0x80...0x85, exact length).
    case steamHaptic([UInt8])
    /// A Valve settings write (Bluetooth LE links only).
    case steamSettings(command: UInt8, triples: [UInt8])
    /// The host's sensor rate request; 0 stops that sensor.
    case motionRate(MotionSensor, hz: UInt16)
    /// The controller's light color, 0...255 per channel. Only a controller whose route reports
    /// a light (`ControllerDevice.Features.light`) performs it. It is a setting, not an effect:
    /// it applies while paused, and the controller's own color returns when the session ends
    /// or the controller leaves.
    case light(red: UInt8, green: UInt8, blue: UInt8)
    /// Adaptive trigger resistance; nil leaves that trigger as it is. Only a controller whose
    /// route reports adaptive triggers (`ControllerDevice.Features.adaptiveTriggers`) performs
    /// it. Like rumble, effects stop at pause, end and departure, and `.off` still applies
    /// while paused. Zone arrays must hold `AdaptiveTriggerEffect.zoneCount` values and every
    /// value must be within 0...1 (positions with start before end), or it is `invalid`.
    case adaptiveTriggers(left: AdaptiveTriggerEffect?, right: AdaptiveTriggerEffect?)
    /// DualSense trigger effect blocks exactly as the host relays them; nil leaves that trigger
    /// as it is. A DualSense whose own HID interface this route holds (macOS) receives them
    /// unchanged. Otherwise each block is decoded as `AdaptiveTriggerEffect.dualSense` does and
    /// performed as `.adaptiveTriggers`; a block with no equivalent turns its trigger off rather
    /// than being approximated. Effects stop at pause, end and departure like `.adaptiveTriggers`,
    /// and an off block still applies while paused.
    case dualSenseTriggers(left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram?)
}

/// What became of one feedback request. Accepted means the request was valid for that
/// controller's route and was handed to it locally; it does not mean the controller performed it.
public enum ControllerFeedbackResult: Sendable, Equatable {
    public enum Route: Sendable, Equatable {
        case nativeSteam(connection: UInt64)
        case gameController
        /// A DualSense's own HID interface, held beside its GameController view (trigger
        /// effect blocks only).
        case nativeDualSense
    }
    case accepted(Route)
    /// Input is paused; new effects wait for resume (stops are still applied).
    case paused
    /// No attached controller on that slot can perform it (for example, a settings write to a
    /// USB or Puck link).
    case unsupported
    /// The request is malformed for its facility (a haptic report of the wrong id or length, a
    /// settings write the protocol does not define); nothing was sent.
    case invalid
    /// The attachment it was addressed to has left the session, even if another controller
    /// now uses the same slot.
    case detached
    /// The session has ended or was replaced.
    case ended
}

/// One controller's attachment to one session: an opaque handle a client can hold across its
/// own asynchronous work. A slot is recycled when a controller leaves; an attachment never is,
/// so feedback addressed to a departed attachment is rejected instead of reaching the slot's
/// next occupant. It carries no device identifier and is meaningful only within the session.
public struct ControllerAttachment: Hashable, Sendable {
    private let id = UUID()
    init() {}
}
