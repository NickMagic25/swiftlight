/// The outcome of offering one controller event to a consumer's transport. Acceptance means the
/// consumer's queue took the event; it is not proof that the host or the game received it.
public enum ControllerDelivery: Sendable, Equatable {
    case accepted
    /// The queue is full for now; the same event may be accepted later.
    case blocked
    /// The route will not carry this event (for example, the host lacks the extension or the
    /// client lacks permission). Retrying does not help.
    case unsupported
    /// The event could not be queued (for example, no stream is running).
    case failed

    public var isAccepted: Bool { self == .accepted }
}

/// Which controls and facilities a client presents to its host for one attached controller.
/// Host emulation is the client's policy; the session only applies the result. It is not the
/// controller's physical identity (see `ControllerDevice`).
public struct ControllerPresentation: Sendable, Equatable {
    public enum Touch: Sendable, Equatable {
        /// Touch is not presented.
        case none
        /// Each physical pad is its own surface (surface = pad, finger 0). A device with one
        /// touch surface (`Features.touchSurface`) presents it as surface 0, finger = contact.
        case separatePads
        /// Both pads are the two halves of one surface (surface 0, finger = pad, x in that half).
        case combinedSurface
    }

    /// Buttons reaching the host; others read as released.
    public var buttons: ControllerButtons
    public var touch: Touch
    public var motion: Bool
    public var battery: Bool
    public var steamAttributes: Bool

    public init(buttons: ControllerButtons, touch: Touch = .none, motion: Bool = false,
                battery: Bool = false, steamAttributes: Bool = false) {
        self.buttons = buttons
        self.touch = touch
        self.motion = motion
        self.battery = battery
        self.steamAttributes = steamAttributes
    }

    /// Everything the controller offers, unfiltered.
    public static func complete(_ device: ControllerDevice) -> ControllerPresentation {
        ControllerPresentation(buttons: device.buttons,
                               touch: device.features.isDisjoint(with: [.touchpads, .touchSurface]) ? .none : .separatePads,
                               motion: device.features.contains(.motion), battery: device.features.contains(.battery),
                               steamAttributes: device.features.contains(.steamAttributes))
    }
}

/// One touch contact event, already laid out for the presentation's surfaces.
public struct ControllerTouch: Sendable, Equatable {
    public enum Phase: UInt8, Sendable {
        case began = 1
        case ended = 2
        case moved = 3
    }
    public var phase: Phase
    public var surface: UInt8
    public var finger: UInt32
    /// Normalized 0...1 within the surface; 0 for an ended contact.
    public var x: Float
    public var y: Float
    /// 0...1; 0 for an ended contact.
    public var pressure: Float

    public init(phase: Phase, surface: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) {
        self.phase = phase
        self.surface = surface
        self.finger = finger
        self.x = x
        self.y = y
        self.pressure = pressure
    }
}

/// What a physical controller is and offers on its current route. Not a host controller type:
/// the client chooses how to present it.
public struct ControllerDevice: Sendable, Equatable {
    public enum Route: Sendable, Equatable {
        /// Apple's GameController framework.
        case gameController
        /// A native 2026 Steam Controller link (macOS HID or iOS Bluetooth LE).
        case nativeSteam(SteamControllerAttributes.Transport)
    }
    public enum Kind: Sendable, Equatable {
        case steamController, xbox, dualSense, dualShock4, nintendo, other
    }
    public struct Features: OptionSet, Sendable, Hashable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
        public static let analogTriggers = Features(rawValue: 1 << 0)
        public static let rumble = Features(rawValue: 1 << 1)
        public static let touchpads = Features(rawValue: 1 << 2)
        public static let motion = Features(rawValue: 1 << 3)
        public static let battery = Features(rawValue: 1 << 4)
        /// Valve's native haptic reports (0x80...0x85).
        public static let steamHaptics = Features(rawValue: 1 << 5)
        /// The host settings relay (Bluetooth LE links only).
        public static let steamSettings = Features(rawValue: 1 << 6)
        public static let steamAttributes = Features(rawValue: 1 << 7)
        /// Separate actuators in the left and right triggers, as the route reports them.
        public static let triggerRumble = Features(rawValue: 1 << 8)
        /// One touch surface tracking up to two contacts (surface 0, finger = contact), as the
        /// route reports it. `touchpads` is two physical pads, one contact each.
        public static let touchSurface = Features(rawValue: 1 << 9)
        /// A light the client may color.
        public static let light = Features(rawValue: 1 << 10)
        /// Adaptive trigger resistance (`AdaptiveTriggerEffect`) on both triggers.
        public static let adaptiveTriggers = Features(rawValue: 1 << 11)
    }

    public var route: Route
    public var kind: Kind
    public var features: Features
    /// The controls this device has on this route.
    public var buttons: ControllerButtons

    public init(route: Route, kind: Kind, features: Features, buttons: ControllerButtons) {
        self.route = route
        self.kind = kind
        self.features = features
        self.buttons = buttons
    }
}
