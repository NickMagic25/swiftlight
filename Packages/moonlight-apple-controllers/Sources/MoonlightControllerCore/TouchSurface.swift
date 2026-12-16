/// One contact on a controller's single touch surface (for example a DualSense or DualShock 4
/// touchpad), normalized 0...1 with the origin at the top left.
public struct TouchContact: Sendable, Equatable {
    public var x: Float
    public var y: Float
    public init(x: Float, y: Float) { self.x = x; self.y = y }
}

/// The contacts present on one touch surface, keyed by finger: 0 for the first contact the
/// surface tracks, 1 for the second.
public typealias TouchContacts = [UInt32: TouchContact]

/// Contact lifecycle for a single touch surface that tracks up to two fingers. The surface is
/// always surface 0; a finger is the contact's tracking index.
public enum TouchSurface {
    /// Suppresses contacts present when the route was acquired until each one lifts, as
    /// `ControllerInputState.Admission` does for held controls.
    public struct Admission: Sendable, Equatable {
        private var held: Set<UInt32>
        public init(held contacts: TouchContacts) { held = Set(contacts.keys) }
        public mutating func admit(_ contacts: TouchContacts) -> TouchContacts {
            held.formIntersection(contacts.keys)
            return contacts.filter { !held.contains($0.key) }
        }
    }

    /// The events that take a host holding `held` to `desired`, in finger order: a contact
    /// only in `desired` begins, one in both whose position changed moves, and one only in
    /// `held` ends. Began and moved carry pressure 1 (the surface reports no force); an ended
    /// contact carries 0 for its position and pressure.
    public static func transitions(from held: TouchContacts, to desired: TouchContacts) -> [ControllerTouch] {
        Set(held.keys).union(desired.keys).sorted().compactMap { finger in
            switch (held[finger], desired[finger]) {
            case (nil, let new?):
                return ControllerTouch(phase: .began, surface: 0, finger: finger, x: new.x, y: new.y, pressure: 1)
            case (let old?, let new?) where old != new:
                return ControllerTouch(phase: .moved, surface: 0, finger: finger, x: new.x, y: new.y, pressure: 1)
            case (_?, nil):
                return ControllerTouch(phase: .ended, surface: 0, finger: finger, x: 0, y: 0, pressure: 0)
            default:
                return nil
            }
        }
    }

    /// The position of a contact whose surface reports it touched, from a GameController
    /// reading (each axis -1...1, +y up; clamped), or nil for a non-finite reading. Whether
    /// there is a contact comes from the surface's touch state, never from the position:
    /// (0, 0) is the centre.
    public static func position(x: Float, y: Float) -> TouchContact? {
        guard x.isFinite, y.isFinite else { return nil }
        let clampedX = min(1, max(-1, x)), clampedY = min(1, max(-1, y))
        return TouchContact(x: (1 + clampedX) / 2, y: 1 - (1 + clampedY) / 2)
    }
}
