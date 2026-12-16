#if canImport(GameController)
import GameController
import MoonlightControllerCore

/// A DualSense's own HID interface, held beside its GameController view for what that view
/// cannot do: exact adaptive-trigger effect blocks and touch contacts with their real state.
/// GameController keeps everything else (buttons, sticks, the touchpad click, motion, battery,
/// light and haptics), so the controller reaches the host once, through one slot.
///
/// Ownership: the link writes only trigger fields (their validity bits alone), and for a slot
/// with a link the manager never sets the triggers through GameController, so one route owns the
/// triggers at a time. Writes are serialized in call order. Whether the system's own writes for
/// the light or haptics leave the triggers alone is a device fact this code cannot establish.
@MainActor protocol DualSenseNativeLink: AnyObject {
    /// Whether the link reads the controller's input reports, so its contacts can be offered.
    var readsTouch: Bool { get }
    var transport: DualSenseHID.Transport { get }
    /// The current contacts whenever they change, on the main actor. Not called after `close`.
    var onTouch: (@MainActor (TouchContacts) -> Void)? { get set }
    /// A trigger write the device refused, with its status, on the main actor.
    var onOutputFailure: (@MainActor (Int32) -> Void)? { get set }
    /// The device went away.
    var onRemoved: (@MainActor () -> Void)? { get set }
    /// Writes the given triggers' blocks (nil leaves that trigger), after every earlier write.
    func writeTriggers(left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram?)
    /// Stops reading and closes the interface after every earlier write. `completion` runs once
    /// no callback can follow.
    func close(completion: @escaping @Sendable () -> Void)
}

/// Why a DualSense slot has no native link, or what became of it. Facts for diagnostics: no
/// device identity.
public enum DualSenseNativeStatus: Sendable, Equatable {
    case bound(DualSenseHID.Transport)
    /// No interface could be tied to this controller with certainty: none was found, or more
    /// than one could be it. The GameController route serves it.
    case unmatched(candidates: Int)
    /// The interface could not be opened (an IOReturn); the GameController route serves it.
    case openFailed(code: Int32)
    /// A trigger write failed (an IOReturn); later trigger effects use the GameController route.
    case outputFailed(code: Int32)
    /// The interface went away while the controller stayed.
    case removed
}
#endif
