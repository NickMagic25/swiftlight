/// Normalized controller buttons. Raw values deliberately equal the GameStream
/// button bits used by Moonlight hosts, so a transport can carry `rawValue`
/// unchanged; bits above `y` carry extended controls (for example grips and
/// pad clicks) set by native adapters. Menu or UI policy belongs to the
/// consuming application.
public struct ControllerButtons: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let up = Self(rawValue: 0x0001)
    public static let down = Self(rawValue: 0x0002)
    public static let left = Self(rawValue: 0x0004)
    public static let right = Self(rawValue: 0x0008)
    public static let menu = Self(rawValue: 0x0010)
    public static let options = Self(rawValue: 0x0020)
    public static let leftStick = Self(rawValue: 0x0040)
    public static let rightStick = Self(rawValue: 0x0080)
    public static let leftShoulder = Self(rawValue: 0x0100)
    public static let rightShoulder = Self(rawValue: 0x0200)
    public static let guide = Self(rawValue: 0x0400)
    public static let a = Self(rawValue: 0x1000)
    public static let b = Self(rawValue: 0x2000)
    public static let x = Self(rawValue: 0x4000)
    public static let y = Self(rawValue: 0x8000)
    /// Back paddles P1...P4 (for example an Xbox Elite controller on its default profile).
    public static let paddle1 = Self(rawValue: 0x010000)
    public static let paddle2 = Self(rawValue: 0x020000)
    public static let paddle3 = Self(rawValue: 0x040000)
    public static let paddle4 = Self(rawValue: 0x080000)
    /// A touchpad's click (for example the DualSense and DualShock 4 touchpad button).
    public static let touchpad = Self(rawValue: 0x100000)
    /// The controller's extra system-adjacent button: Share, Capture, Mute or similar.
    public static let misc = Self(rawValue: 0x200000)
}

/// A bounded, value-owned sample. The platform framework already applies the
/// controller's dead zone; streaming does not add another one here.
public struct ControllerInputState: Equatable, Sendable {
    public let buttons: ControllerButtons
    public let leftTrigger, rightTrigger: UInt8
    public let leftX, leftY, rightX, rightY: Int16
    public static let neutral = Self()
    public init(buttons: ControllerButtons = [], leftTrigger: Float = 0, rightTrigger: Float = 0,
                leftX: Float = 0, leftY: Float = 0, rightX: Float = 0, rightY: Float = 0) {
        self.buttons = buttons
        self.leftTrigger = Self.trigger(leftTrigger); self.rightTrigger = Self.trigger(rightTrigger)
        self.leftX = Self.axis(leftX); self.leftY = Self.axis(leftY)
        self.rightX = Self.axis(rightX); self.rightY = Self.axis(rightY)
    }
    /// The same sample with only `buttons` pressed among its buttons (axes and triggers unchanged).
    public func keeping(_ buttons: ControllerButtons) -> Self {
        .init(buttons: self.buttons.intersection(buttons), leftTrigger: leftTrigger, rightTrigger: rightTrigger,
              leftX: leftX, leftY: leftY, rightX: rightX, rightY: rightY)
    }
    private init(buttons: ControllerButtons, leftTrigger: UInt8, rightTrigger: UInt8,
                 leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) {
        self.buttons = buttons; self.leftTrigger = leftTrigger; self.rightTrigger = rightTrigger
        self.leftX = leftX; self.leftY = leftY; self.rightX = rightX; self.rightY = rightY
    }
    private static func trigger(_ value: Float) -> UInt8 {
        guard value.isFinite else { return 0 }
        return UInt8(min(1, max(0, value)) * 255)
    }
    private static func axis(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(min(1, max(-1, value)) * 32767)
    }

    /// Suppress controls held when the route was acquired until they return to
    /// neutral. Selecting a game with A must not also press A in that game, and
    /// capture resumption must not resurrect input released during suspension.
    public struct Admission: Sendable {
        private var buttons: ControllerButtons
        private var leftTrigger, rightTrigger, leftStick, rightStick: Bool
        public init(held input: ControllerInputState) {
            buttons = input.buttons
            leftTrigger = input.leftTrigger != 0; rightTrigger = input.rightTrigger != 0
            leftStick = input.leftX != 0 || input.leftY != 0
            rightStick = input.rightX != 0 || input.rightY != 0
        }
        public mutating func admit(_ input: ControllerInputState) -> ControllerInputState {
            buttons.formIntersection(input.buttons)
            if input.leftTrigger == 0 { leftTrigger = false }
            if input.rightTrigger == 0 { rightTrigger = false }
            if input.leftX == 0 && input.leftY == 0 { leftStick = false }
            if input.rightX == 0 && input.rightY == 0 { rightStick = false }
            return ControllerInputState(buttons: input.buttons.subtracting(buttons),
                leftTrigger: leftTrigger ? 0 : input.leftTrigger, rightTrigger: rightTrigger ? 0 : input.rightTrigger,
                leftX: leftStick ? 0 : input.leftX, leftY: leftStick ? 0 : input.leftY,
                rightX: rightStick ? 0 : input.rightX, rightY: rightStick ? 0 : input.rightY)
        }
    }
}
