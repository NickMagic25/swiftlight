import Foundation
import MoonlightControllerCore

// Menu policy is Swiftlight's: which controls navigate, activate or go back in
// the app's own screens. The controller values come from MoonlightControllerCore.

public enum MenuControllerDirection: Equatable, Sendable { case up, down, left, right }
public enum MenuControllerAction: Equatable, Sendable {
    case move(MenuControllerDirection)
    case activate, back, settings
}

/// Edge-triggered menu commands with hysteresis and one bounded repeat per tick.
/// Input values remain independent of display layout and platform UI frameworks.
public struct ControllerMenuInputState: Sendable {
    private var previousButtons: ControllerButtons = []
    private var direction: MenuControllerDirection?
    private var nextRepeat: TimeInterval?
    public var isRepeating: Bool { nextRepeat != nil }
    public init(held input: ControllerInputState = .neutral) {
        previousButtons = input.buttons
        direction = Self.direction(input, previous: nil)
    }
    public mutating func consume(_ input: ControllerInputState, at time: TimeInterval) -> [MenuControllerAction] {
        let pressed = input.buttons.subtracting(previousButtons)
        previousButtons = input.buttons
        let nextDirection = Self.direction(input, previous: direction)
        var actions: [MenuControllerAction] = []
        if nextDirection != direction {
            direction = nextDirection
            nextRepeat = nextDirection == nil ? nil : time + 0.4
            if let nextDirection { actions.append(.move(nextDirection)) }
        } else if let action = repeatAction(at: time) { actions.append(action) }
        // Conflicting face-button edges never activate and cancel in one sample.
        if pressed.contains(.b) { actions.append(.back) }
        else if pressed.contains(.menu) { actions.append(.settings) }
        else if pressed.contains(.a) { actions.append(.activate) }
        return actions
    }
    public mutating func repeatAction(at time: TimeInterval) -> MenuControllerAction? {
        guard let direction, let nextRepeat, time.isFinite, time >= nextRepeat else { return nil }
        self.nextRepeat = time + 0.12
        return .move(direction)
    }
    private static func direction(_ input: ControllerInputState, previous: MenuControllerDirection?) -> MenuControllerDirection? {
        let digitalX = (input.buttons.contains(.right) ? 1 : 0) - (input.buttons.contains(.left) ? 1 : 0)
        let digitalY = (input.buttons.contains(.up) ? 1 : 0) - (input.buttons.contains(.down) ? 1 : 0)
        if digitalX != 0 || digitalY != 0 {
            if digitalY != 0 { return digitalY > 0 ? .up : .down }
            return digitalX > 0 ? .right : .left
        }
        let x = Int(input.leftX), y = Int(input.leftY)
        let candidate: MenuControllerDirection = abs(y) >= abs(x) ? (y >= 0 ? .up : .down) : (x >= 0 ? .right : .left)
        let threshold = candidate == previous ? 11_468 : 18_021
        guard max(abs(x), abs(y)) >= threshold else { return nil }
        return candidate
    }
}
