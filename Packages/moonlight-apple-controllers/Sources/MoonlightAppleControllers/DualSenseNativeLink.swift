#if canImport(GameController)
import Foundation
import GameController
import MoonlightControllerCore

/// A DualSense's own HID interface, held beside its GameController view for what that view
/// cannot do: exact adaptive-trigger effect blocks and touch contacts with their real state.
/// GameController keeps everything else (buttons, sticks, the touchpad click, motion, battery,
/// light and haptics), so the controller reaches the host once, through one slot.
///
/// Ownership: the link writes only trigger fields (their validity bits alone). While a slot's
/// link accepts writes it owns that controller's triggers for both feedback APIs: raw blocks go
/// unchanged and typed effects go as the controller's own factory blocks, so the manager never
/// also sets them through GameController. After a refused write GameController owns them for
/// both. Writes are serialized in call order. Whether the system's own writes for the light or
/// haptics leave the triggers alone is a device fact this code cannot establish.
///
/// Touch provenance: a link that numbers its publications lets the manager tell contacts
/// published before a pause, resume or new binding from later ones. `touchSnapshot()` is the
/// latest published state, possibly newer than deliveries still queued for `onTouch`.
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
    /// The contacts this link last published with their number, or nil if it does not number
    /// them. Contacts are nil until the first report.
    func touchSnapshot() -> DualSenseTouchSnapshot?
    /// The number of the contacts `onTouch` is delivering now, or nil if the link does not
    /// number them.
    var deliveringPublication: UInt64? { get }
}

extension DualSenseNativeLink {
    func touchSnapshot() -> DualSenseTouchSnapshot? { nil }
    var deliveringPublication: UInt64? { nil }
}

/// The contacts a link last published, numbered in publication order from 1 (0 before any).
struct DualSenseTouchSnapshot: Sendable, Equatable {
    var publication: UInt64
    var contacts: TouchContacts?
}

/// The touch side of a link's report queue: turns each report's records into numbered contact
/// snapshots, only when they change, and keeps the latest for the main actor. `publish` runs on
/// the link's queue; `snapshot` anywhere.
final class DualSenseTouchPublisher: @unchecked Sendable {
    private let lock = NSLock()
    private var tracker = DualSenseTouchTracker()
    private var latest = DualSenseTouchSnapshot(publication: 0, contacts: nil)

    /// The snapshots to deliver for one report, in order, each with its number.
    func publish(_ records: [DualSenseHID.TouchRecord]) -> [(publication: UInt64, contacts: TouchContacts)] {
        lock.lock(); defer { lock.unlock() }
        var published: [(publication: UInt64, contacts: TouchContacts)] = []
        for contacts in tracker.update(records) where contacts != latest.contacts {
            latest = DualSenseTouchSnapshot(publication: latest.publication + 1, contacts: contacts)
            published.append((latest.publication, contacts))
        }
        return published
    }

    func snapshot() -> DualSenseTouchSnapshot {
        lock.lock(); defer { lock.unlock() }
        return latest
    }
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
