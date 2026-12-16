#if canImport(GameController)
import GameController
import MoonlightControllerCore

/// Samples an Apple GameController extended gamepad into the package's
/// normalized values. The framework has already applied the controller's dead
/// zone; this adapter adds none. Call it on the queue that delivers the
/// controller's value-changed handlers (Swiftlight uses the main actor).
public enum ExtendedGamepadInput {
    /// Every button the adapter reads, paired with the normalized flag it sets.
    /// Optional elements a profile lacks (for example Home or Options) are nil.
    ///
    /// An Xbox profile adds its own elements as GameController reports them: Share (Xbox Series
    /// controllers and later) and the back paddles (an Elite controller, directly addressable
    /// only on its default profile). Each is nil where the controller has none.
    /// A PlayStation profile (DualSense, DualShock 4) adds its touchpad's click.
    public static func buttonMappings(_ pad: GCExtendedGamepad) -> [(GCControllerButtonInput?, ControllerButtons)] {
        var mappings: [(GCControllerButtonInput?, ControllerButtons)] = [
            (pad.buttonA, .a), (pad.buttonB, .b), (pad.buttonX, .x), (pad.buttonY, .y),
            (pad.dpad.up, .up), (pad.dpad.down, .down), (pad.dpad.left, .left), (pad.dpad.right, .right),
            (pad.leftShoulder, .leftShoulder), (pad.rightShoulder, .rightShoulder),
            (pad.buttonMenu, .menu), (pad.buttonOptions, .options), (pad.buttonHome, .guide),
            (pad.leftThumbstickButton, .leftStick), (pad.rightThumbstickButton, .rightStick)]
        if let button = touchpadButton(pad) { mappings.append((button, .touchpad)) }
        if let xbox = pad as? GCXboxGamepad {
            mappings += [(xbox.buttonShare, .misc),
                         (xbox.paddleButton1, .paddle1), (xbox.paddleButton2, .paddle2),
                         (xbox.paddleButton3, .paddle3), (xbox.paddleButton4, .paddle4)]
        }
        return mappings
    }

    /// A PlayStation profile's touchpad click.
    static func touchpadButton(_ pad: GCExtendedGamepad) -> GCControllerButtonInput? {
        (pad as? GCDualSenseGamepad)?.touchpadButton ?? (pad as? GCDualShockGamepad)?.touchpadButton
    }

    /// The profile's touch surfaces that report contact state (`GCControllerTouchpad`), in
    /// element-name order, at most two: finger 0 and 1. The DualSense and DualShock 4
    /// location pads are not among them: Apple documents that their values do not say
    /// whether anything touches the surface, so they never make a contact.
    static func touchpads(_ pad: GCExtendedGamepad) -> [GCControllerTouchpad] {
        pad.touchpads.sorted { $0.key < $1.key }.prefix(2).map(\.value)
    }

    /// The contacts the profile's touch surfaces report as down or moving, at their current
    /// positions; empty for a profile without such a surface.
    public static func touchContacts(_ pad: GCExtendedGamepad) -> TouchContacts {
        var contacts: TouchContacts = [:]
        for (finger, touchpad) in touchpads(pad).enumerated() where touchpad.touchState != .up {
            contacts[UInt32(finger)] = TouchSurface.position(x: touchpad.touchSurface.xAxis.value, y: touchpad.touchSurface.yAxis.value)
        }
        return contacts
    }

    /// Every element whose value contributes to `state(_:)`: the mapped buttons,
    /// both triggers, the D-pad and both thumbsticks with their axes.
    public static func gameplayElements(_ pad: GCExtendedGamepad) -> [GCControllerElement] {
        var elements: [GCControllerElement] = buttonMappings(pad).compactMap { $0.0 }
        elements += [pad.leftTrigger, pad.rightTrigger,
            pad.dpad, pad.dpad.xAxis, pad.dpad.yAxis,
            pad.leftThumbstick, pad.leftThumbstick.xAxis, pad.leftThumbstick.yAxis,
            pad.rightThumbstick, pad.rightThumbstick.xAxis, pad.rightThumbstick.yAxis]
        return elements
    }

    /// The gamepad's current buttons, triggers and sticks.
    public static func state(_ pad: GCExtendedGamepad) -> ControllerInputState {
        var buttons: ControllerButtons = []
        for (button, flag) in buttonMappings(pad) where button?.isPressed == true { buttons.insert(flag) }
        return ControllerInputState(buttons: buttons, leftTrigger: pad.leftTrigger.value, rightTrigger: pad.rightTrigger.value,
            leftX: pad.leftThumbstick.xAxis.value, leftY: pad.leftThumbstick.yAxis.value,
            rightX: pad.rightThumbstick.xAxis.value, rightY: pad.rightThumbstick.yAxis.value)
    }
}
#endif
